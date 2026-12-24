// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Shared Native Apple Metal 4 Runtime (iOS 26+ / MTLGPUFamilyMetal4) with clean
// runtime Metal 3 fallback (iOS 18–25) for BeetleMetalCore (RHI + Presentation).
//
// Metal 4 architecture:
//   - MTL4CommandQueue + dedicated high-QoS feedbackQueue + MTLResidencySet
//   - Triple-buffered reusable MTL4CommandAllocator + MTL4CommandBuffer
//   - Triple-buffered 256B-aligned Uniform Ring Buffer (replaces set*Bytes)
//   - Persistent MTL4ArgumentTable (vertex, fragment, compute + dedicated sync tables)
//   - Unified MTL4ComputeCommandEncoder for compute, copy/blit, and mipmaps
//   - Explicit MTL4VisibilityOptionDevice stage barriers (inter-encoder & intra-encoder)
//   - MTL4Compiler + MTL4FXSpatialScaler with dedicated MTLFence
//   - Deferred resource retirement tied to FIFO MTL4CommitFeedback completion
//   - Exact Metal 4 drawable lifecycle: waitForDrawable -> commit -> signalDrawable -> present
//   - Clean MTLSharedEvent cross-queue bridge for optional NeoSlangRenderer (Metal 3) hook

#ifndef BEETLE_METAL_MTL4_CONTEXT_H
#define BEETLE_METAL_MTL4_CONTEXT_H

#import <Availability.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>

#include "BeetleMetalCoreABI.h"

#if defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)
#define BEETLE_HAVE_MTL4_SDK 1
#else
#define BEETLE_HAVE_MTL4_SDK 0
#endif

namespace BeetleMetal {

static constexpr uint32_t kRuntimeInFlight     = 3u;
static constexpr uint32_t kMaxFiSnapSlots      = 5u;
static constexpr size_t   kUniformRingBytes    = 2u * 1024u * 1024u; // 2 MiB per slot (8192 x 256B uniforms)
static constexpr size_t   kSyncUniformBytes    = 256u * 1024u;
static constexpr size_t   kUniformAlign        = 256u;
static constexpr uint32_t kMaxPendingDrawables = 4u;
static constexpr uint32_t kMaxGpuSpansPerSlot  = 96u;
static constexpr uint32_t kMaxTsEntriesPerSlot = kMaxGpuSpansPerSlot * 2u;

enum class GpuPassStage : uint8_t {
    Vram        = 0, // VRAM buffer->tex blits, masked uploads, resolve-to-VRAM16, VRAM copies
    Raster      = 1, // PS1 GP0 draw batches & surface clears
    Scanout     = 2, // scanoutComposePso compute pass
    PreResolve  = 3, // Step-0 psx_preresolve_frag
    MetalFx     = 4, // Pass A MetalFX Spatial / FSR1 EASU+RCAS
    Post        = 5, // Pass B CAS / FXAA / Anime4K / CRT
    SmaaEdge    = 6, // Pass C1 psx_smaa_edge_frag
    SmaaWeight  = 7, // Pass C2 psx_smaa_weight_frag
    SmaaBlend   = 8, // Pass C3 psx_smaa_blend_frag (unfused)
    Bloom       = 9, // Pass E Bloom extract + H/V blur
    FrameInterp = 10, // Pass F Optical Flow + MetalFX Frame Interpolation
    Present     = 11, // Pass G psx_present_* / blank clear to drawable
    Count       = 12,
};

struct GpuPassWindowSnapshot {
    uint32_t sampleCount = 0;
    uint32_t overflowFrames = 0;
    bool timestampAvailable = false;
    double totalGpuMs = 0.0;
    double offscreenGpuMs = 0.0;
    double presentCbGpuMs = 0.0;
    double drawableWaitGapMs = 0.0;
    double spanWallMs = 0.0;
    double stageMs[(size_t)GpuPassStage::Count] = {};
};

struct BufferToTexCopyItem {
    id<MTLBuffer> srcBuf = nil;
    uint32_t srcOffset = 0;
    uint32_t bytesPerRow = 0;
    uint32_t dstX = 0;
    uint32_t dstY = 0;
    uint32_t w = 0;
    uint32_t h = 0;
};

struct TexToTexCopyItem {
    uint32_t srcX = 0;
    uint32_t srcY = 0;
    uint32_t dstX = 0;
    uint32_t dstY = 0;
    uint32_t w = 0;
    uint32_t h = 0;
};

struct TexToBufCopyItem {
    uint32_t srcX = 0;
    uint32_t srcY = 0;
    uint32_t w = 0;
    uint32_t h = 0;
    uint32_t dstOffset = 0;
    uint32_t dstBytesPerRow = 0;
};

class MetalRuntime {
public:
    bool Init(id<MTLDevice> dev) {
        if (!dev) return false;
        device_ = dev;
        useMetal4_ = false;
        pendingRetire_ = [NSMutableArray array];

#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            if (dev.hasUnifiedMemory && [dev supportsFamily:MTLGPUFamilyMetal4]) {
                if (InitMetal4Locked(dev)) {
                    useMetal4_ = true;
                    return true;
                }
                CleanupMetal4Partial();
            }
        }
#endif

        // Clean fallback for iOS 18–25 or GPUs without MTLGPUFamilyMetal4
        queue3_ = [dev newCommandQueue];
        return queue3_ != nil;
    }

    bool IsMetal4Active() const { return useMetal4_; }
    bool IsAsyncPresentReady() const {
        return useMetal4_ && (presentQ4_ != nil) && (fiReadyEvent_ != nil);
    }
    uint64_t GetFiReadySignaledValue() const {
        return fiReadyEvent_ ? fiReadyEvent_.signaledValue : 0ull;
    }
    id<MTLDevice> Device() const { return device_; }
    id<MTLCommandQueue> Queue3() { return EnsureQueue3(); }
    id Compiler4() const { return compiler4_; }
    id ActiveCb4() const { return activeCb4_; }
    id<MTLCommandBuffer> ActiveCb3() const { return activeCb3_; }
    bool IsFrameCmdOpen() const { return frameCmdOpen_; }
    bool FrameHadAsyncCommit() const { return frameHadAsyncCommit_; }
    id VertArgTable() const { return vertArgTable_; }
    id FragArgTable() const { return fragArgTable_; }
    id CompArgTable() const { return compArgTable_; }

    void SetErrorLogCallback(void (*fn)(const char*)) {
        errorLogFn_.store(fn, std::memory_order_release);
    }

    void MarkConsumerBarrierNeeded() { needConsumerBarrier_ = true; }
    bool ConsumeNeedConsumerBarrier() {
        bool v = needConsumerBarrier_;
        needConsumerBarrier_ = false;
        return v;
    }

    // ------------------------------------------------------------------------
    // Explicit Metal 4 Residency & Deferred Lifetime Tracking
    // ------------------------------------------------------------------------

    void TrackAllocation(id obj) {
        if (!useMetal4_ || !obj || !resSet_) return;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            if ([obj conformsToProtocol:@protocol(MTLTexture)]) {
                if ([(id<MTLTexture>)obj storageMode] == MTLStorageModeMemoryless) {
                    return;
                }
            }
            if ([obj conformsToProtocol:@protocol(MTLAllocation)]) {
                std::lock_guard<std::mutex> lk(resMutex_);
                [(id<MTLResidencySet>)resSet_ addAllocation:(id<MTLAllocation>)obj];
                resDirty_ = true;
            }
        }
#endif
    }

    // Keep evicted/resized textures alive AND resident until the next FIFO commit completes.
    void RetireAllocation(id obj) {
        if (!useMetal4_ || !obj) return;
        if ([obj conformsToProtocol:@protocol(MTLTexture)]) {
            if ([(id<MTLTexture>)obj storageMode] == MTLStorageModeMemoryless) {
                return;
            }
        }
        std::lock_guard<std::mutex> lk(resMutex_);
        if (!pendingRetire_) pendingRetire_ = [NSMutableArray array];
        [pendingRetire_ addObject:obj];
    }

    // Attach (or swap) CAMetalLayer.residencySet onto q4_ and return the exact attached handle.
    // Re-verifying on resize/present handles layers whose residencySet appears after window attach.
    id AttachLayerResidencyHandle(CAMetalLayer* layer, id prevSet) {
        if (!useMetal4_ || !q4_) return nil;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTLResidencySet> newSet =
                (layer && [layer respondsToSelector:@selector(residencySet)]) ? layer.residencySet : nil;
            if (newSet == prevSet) return prevSet;
            std::lock_guard<std::mutex> lk(commitMutex_);
            id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
            id<MTL4CommandQueue> pq = (id<MTL4CommandQueue>)presentQ4_;
            if (prevSet) {
                [q removeResidencySet:(id<MTLResidencySet>)prevSet];
                if (pq) [pq removeResidencySet:(id<MTLResidencySet>)prevSet];
            }
            if (newSet) {
                [q addResidencySet:newSet];
                if (pq) [pq addResidencySet:newSet];
            }
            return newSet;
        }
#endif
        return nil;
    }

    void DetachResidencyHandle(id prevSet) {
        if (!useMetal4_ || !prevSet || !q4_) return;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lk(commitMutex_);
            [(id<MTL4CommandQueue>)q4_ removeResidencySet:(id<MTLResidencySet>)prevSet];
            if (presentQ4_) {
                [(id<MTL4CommandQueue>)presentQ4_ removeResidencySet:(id<MTLResidencySet>)prevSet];
            }
        }
#endif
    }

    void ForceResidencyRefreshOnNextCommit() {
        if (!useMetal4_) return;
        std::lock_guard<std::mutex> lk(resMutex_);
        resDirty_ = true;
    }

    // Flush any pending residency removals and scrub persistent argument table texture slots
    // between game sessions so no freed Session 1 gpuResourceID lingers into Session 2.
    void FlushResidencyAndResetArgTables(id<MTLTexture> fallbackTex) {
        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
        loggedCommitErrors_.store(0u, std::memory_order_relaxed);
        needResidencyRefresh_.store(false, std::memory_order_relaxed);
        needConsumerBarrier_ = false;
        if (!useMetal4_) return;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                CommitResidencyIfDirtyLocked();
            }
            if (fallbackTex) {
                const MTLResourceID dummyId = fallbackTex.gpuResourceID;
                id tables[4] = { fragArgTable_, compArgTable_, syncFragArgTable_, asyncPresFragArgTable_ };
                for (id tbl : tables) {
                    if (!tbl) continue;
                    id<MTL4ArgumentTable> at = (id<MTL4ArgumentTable>)tbl;
                    for (NSUInteger idx = 0; idx < 6; ++idx) {
                        [at setTexture:dummyId atIndex:idx];
                    }
                }
            }
        }
#endif
    }

    // ------------------------------------------------------------------------
    // Frame Slot, Uniform Ring, and Command Buffer Lifecycle
    // ------------------------------------------------------------------------

    void BeginSlot(uint32_t slotIndex) {
        if (useMetal4_) {
            if (needResidencyRefresh_.exchange(false, std::memory_order_acq_rel)) {
                ForceResidencyRefreshOnNextCommit();
            }
            if (consecutiveCommitErrors_.load(std::memory_order_acquire) >= 3u) {
                RecoverFromPersistentMetal4Fault();
            }
        }
        activeSlot_ = slotIndex % kRuntimeInFlight;
        uniformCursor_ = 0;
        pendingDrawableCount_ = 0;
        ClearPendingMainWaitFiSnaps();
        frameCbPhase_ = FrameCbPhase::Offscreen;
        frameHadAsyncCommit_ = false;
        m3MidCommitted_ = false;
        needConsumerBarrier_ = nextSlotNeedsConsumerBarrier_;
        nextSlotNeedsConsumerBarrier_ = false;
        slotTsCursor_[activeSlot_] = 0;
        slotSpanCount_[activeSlot_] = 0;
        slotSpanOverflow_[activeSlot_] = false;
        std::memset(slotSyncStageMs_[activeSlot_], 0, sizeof(slotSyncStageMs_[activeSlot_]));
        activeGpuSpanOpen_ = false;
#if BEETLE_HAVE_MTL4_SDK
        if (useMetal4_) {
            auto& st = slotFlight_[activeSlot_];
            {
                std::lock_guard<std::mutex> lk(st.cbMutex);
                st.sem = nil;
                st.releaseSem = false;
                st.lastGpuMsOut = nullptr;
                st.extraGpuMsOut = nullptr;
                st.midGpuMs = 0.0;
                st.offscreenGpuMs = 0.0;
                st.presentGpuMs = 0.0;
                st.offStartSec = 0.0;
                st.offEndSec = 0.0;
                st.presStartSec = 0.0;
                st.presEndSec = 0.0;
                st.hasOffTiming = false;
                st.hasPresTiming = false;
                st.hadError = false;
                st.hadGpuWork = false;
                st.hasTsSnap = false;
                st.tsHeap = nil;
                st.tsFreq = 0;
            }
            st.pending.store(1u, std::memory_order_release);
            slotFlightActive_ = true;
            if (tsHeap_[activeSlot_]) {
                if (@available(iOS 26.0, *)) {
                    [(id<MTL4CounterHeap>)tsHeap_[activeSlot_] invalidateCounterRange:
                        NSMakeRange(0, kMaxTsEntriesPerSlot)];
                }
            }
        } else {
            slotFlightActive_ = false;
        }
#else
        slotFlightActive_ = false;
#endif
    }

    int BeginGpuPass(GpuPassStage stage) {
        const uint32_t s = activeSlot_;
        if (!useMetal4_ || s >= kRuntimeInFlight || !tsHeap_[s] || timestampFreq_ == 0 || activeGpuSpanOpen_) return -1;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            if (!EnsureFrameCommandBuffer() || !activeCb4_) return -1;
            if (slotSpanCount_[s] >= kMaxGpuSpansPerSlot ||
                slotTsCursor_[s] + 2u > kMaxTsEntriesPerSlot) {
                slotSpanOverflow_[s] = true;
                return -1;
            }
            const uint16_t startIdx = uint16_t(slotTsCursor_[s]);
            slotTsCursor_[s] += 2u;
            [(id<MTL4CommandBuffer>)activeCb4_ writeTimestampIntoHeap:(id<MTL4CounterHeap>)tsHeap_[s]
                                                              atIndex:startIdx];
            activeGpuSpanOpen_ = true;
            activeGpuSpanStage_ = static_cast<uint8_t>(stage);
            return int(startIdx);
        }
#else
        (void)stage;
#endif
        return -1;
    }

    void EndGpuPass(int token) {
        if (token < 0 || !activeGpuSpanOpen_) return;
        activeGpuSpanOpen_ = false;
#if BEETLE_HAVE_MTL4_SDK
        const uint32_t s = activeSlot_;
        if (useMetal4_ && s < kRuntimeInFlight && tsHeap_[s] && frameCmdOpen_ && activeCb4_) {
            if (@available(iOS 26.0, *)) {
                const uint16_t startIdx = uint16_t(token);
                const uint16_t endIdx = uint16_t(startIdx + 1u);
                if (endIdx < kMaxTsEntriesPerSlot && slotSpanCount_[s] < kMaxGpuSpansPerSlot) {
                    [(id<MTL4CommandBuffer>)activeCb4_ writeTimestampIntoHeap:(id<MTL4CounterHeap>)tsHeap_[s]
                                                                      atIndex:endIdx];
                    slotSpans_[s][slotSpanCount_[s]++] = GpuPassSpan{ activeGpuSpanStage_, startIdx, endIdx };
                }
            }
        }
#endif
    }

    GpuPassWindowSnapshot TakeGpuPassWindow() {
        std::lock_guard<std::mutex> lk(gpuPassMutex_);
        GpuPassWindowSnapshot out = gpuPassWin_;
        out.timestampAvailable = (useMetal4_ && tsHeap_[0] != nil && timestampFreq_ > 0);
        gpuPassWin_ = GpuPassWindowSnapshot{};
        return out;
    }

    void ResetGpuPassWindow() {
        std::lock_guard<std::mutex> lk(gpuPassMutex_);
        gpuPassWin_ = GpuPassWindowSnapshot{};
    }

    bool HasUniformSpace(size_t bytes) const {
        if (!useMetal4_) return true;
        const size_t aligned = (bytes + (kUniformAlign - 1u)) & ~(kUniformAlign - 1u);
        return (size_t(uniformCursor_) + aligned) <= kUniformRingBytes;
    }

    uint64_t AllocUniform(const void* data, size_t bytes) {
        if (!useMetal4_ || !data || bytes == 0) return 0;
        id<MTLBuffer> buf = uniformRing_[activeSlot_];
        if (!buf) return 0;
        const uint32_t aligned = uint32_t((bytes + (kUniformAlign - 1u)) & ~(kUniformAlign - 1u));
        if (size_t(uniformCursor_) + aligned > kUniformRingBytes) {
            // Defensive wrap (caller checks HasUniformSpace in FlushBatch before overflowing)
            uniformCursor_ = 0;
        }
        const uint32_t off = uniformCursor_;
        std::memcpy(reinterpret_cast<uint8_t*>(buf.contents) + off, data, bytes);
        uniformCursor_ = off + aligned;
        return buf.gpuAddress + uint64_t(off);
    }

    void SetNextSlotNeedsConsumerBarrier() {
        if (useMetal4_) {
            nextSlotNeedsConsumerBarrier_ = true;
        }
    }

    bool EnsureFrameCommandBuffer() {
        if (frameCmdOpen_) return true;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id allocObj = nil;
                id cbObj = nil;
                switch (frameCbPhase_) {
                    case FrameCbPhase::Offscreen:
                        allocObj = slotAlloc_[activeSlot_];
                        cbObj = slotCb_[activeSlot_];
                        break;
                    case FrameCbPhase::OffscreenCont:
                        allocObj = slotContAlloc_[activeSlot_];
                        cbObj = slotContCb_[activeSlot_];
                        break;
                    case FrameCbPhase::PresentMid:
                        allocObj = presentMidAlloc_[activeSlot_];
                        cbObj = presentMidCb_[activeSlot_];
                        break;
                    case FrameCbPhase::PresentFinal:
                        allocObj = presentAlloc_[activeSlot_];
                        cbObj = presentCb_[activeSlot_];
                        break;
                }
                id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)allocObj;
                id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)cbObj;
                if (!alloc || !cb) return false;
                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];
                activeCb4_ = cb;
                frameCmdOpen_ = true;
                return true;
            }
#endif
            return false;
        }
        if (!queue3_) return false;
        activeCb3_ = [queue3_ commandBuffer];
        activeCb3_.label = @"BeetleMetalFrame";
        frameCmdOpen_ = (activeCb3_ != nil);
        return frameCmdOpen_;
    }

    void ClearPendingMainWaitFiSnaps() {
        for (uint32_t i = 0; i < kMaxPendingMainWaits; ++i) {
            pendingMainWaitSnapIdx_[i] = -1;
            pendingMainWaitConsumedVal_[i] = 0;
        }
        pendingMainWaitCount_ = 0;
    }

    // Queue a GPU-to-GPU wait on q4_ before the next offscreen commit writes into FI snapshot `snapIdx`
    // (supports up to 2 waits so recycling `fiCurrTex_[i]` can wait on both slot `i` and slot `i+1`).
    void QueueMainWaitFiSnapConsumed(uint32_t snapIdx, uint64_t consumedVal) {
        if (!useMetal4_ || snapIdx >= kMaxFiSnapSlots) return;
        for (uint32_t i = 0; i < pendingMainWaitCount_; ++i) {
            if (pendingMainWaitSnapIdx_[i] == int(snapIdx)) {
                pendingMainWaitConsumedVal_[i] = std::max(pendingMainWaitConsumedVal_[i], consumedVal);
                return;
            }
        }
        if (pendingMainWaitCount_ < kMaxPendingMainWaits) {
            pendingMainWaitSnapIdx_[pendingMainWaitCount_] = int(snapIdx);
            pendingMainWaitConsumedVal_[pendingMainWaitCount_] = consumedVal;
            pendingMainWaitCount_++;
        }
    }

    // Submit the open offscreen CB (containing raster + post + SMAA + Optical Flow + MetalFX FI)
    // on q4_, preceded by any queued consumed-event waits and followed by signaling fiReadyEvent_
    // so the dedicated 120 Hz CADisplayLink PresentThread can sample the snapshot asynchronously
    // without ever blocking the emulation thread in [CAMetalLayer nextDrawable].
    bool FlushOffscreenAndSignalFiReady(uint64_t& outReadyVal) {
        outReadyVal = 0;
        if (!useMetal4_ || !frameCmdOpen_ || !activeCb4_ || !q4_ || !fiReadyEvent_) {
            ClearPendingMainWaitFiSnaps();
            return false;
        }
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint64_t readyVal = fiReadyEventVal_.fetch_add(1u, std::memory_order_acq_rel) + 1u;
            const uint32_t waitCount = pendingMainWaitCount_;
            int waitSnap[kMaxPendingMainWaits] = { pendingMainWaitSnapIdx_[0], pendingMainWaitSnapIdx_[1] };
            uint64_t waitVal[kMaxPendingMainWaits] = { pendingMainWaitConsumedVal_[0], pendingMainWaitConsumedVal_[1] };
            ClearPendingMainWaitFiSnaps();

            const uint32_t s = activeSlot_;
            id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)activeCb4_;
            activeCb4_ = nil;
            frameCmdOpen_ = false;
            frameCbPhase_ = FrameCbPhase::PresentFinal;
            needConsumerBarrier_ = false;
            frameHadAsyncCommit_ = true;
            [cb endCommandBuffer];

            if (slotFlightActive_) {
                auto& st = slotFlight_[s];
                {
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    st.hadGpuWork = true;
                }
                st.pending.fetch_add(1u, std::memory_order_acq_rel);
            }
            const bool trackFlight = slotFlightActive_;
            NSArray* retireBatch = TakePendingRetireBatch();
            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                NSError* fbErr = fb.error;
                if (trackFlight) {
                    auto& st = slotFlight_[s];
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    if (fbErr) {
                        st.hadError = true;
                        NoteMetal4FeedbackError("offscreen_fi", fbErr);
                    } else {
                        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                        const double t0 = fb.GPUStartTime;
                        const double t1 = fb.GPUEndTime;
                        if (t1 > t0) {
                            st.offscreenGpuMs += (t1 - t0) * 1000.0;
                            if (!st.hasOffTiming) {
                                st.offStartSec = t0;
                                st.offEndSec = t1;
                                st.hasOffTiming = true;
                            } else {
                                if (t0 < st.offStartSec) st.offStartSec = t0;
                                if (t1 > st.offEndSec) st.offEndSec = t1;
                            }
                        }
                    }
                } else if (fbErr) {
                    NoteMetal4FeedbackError("offscreen_fi", fbErr);
                } else {
                    consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                }
                if (retireBatch.count > 0) {
                    RemoveRetiredAllocations(retireBatch);
                }
                if (trackFlight) {
                    ReleaseSlotFlightRef(s);
                }
            }];

            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                CommitResidencyIfDirtyLocked();
                id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
                for (uint32_t wi = 0; wi < waitCount; ++wi) {
                    EmitMainWaitFiSnapConsumedLocked(q, waitSnap[wi], waitVal[wi]);
                }
                id<MTL4CommandBuffer> cbs[1] = { cb };
                [q commit:cbs count:1 options:opts];
                [q signalEvent:fiReadyEvent_ value:readyVal];
            }
            outReadyVal = readyVal;
            return true;
        }
#endif
        return false;
    }

    // Dedicated Metal 4 PresentThread submission (1 single drawable per 120 Hz VSYNC tick).
    // Uses isolated command allocators/CBs/argument tables/uniform buffers on presentQ4_,
    // synchronized GPU-to-GPU with q4_ via fiReadyEvent_ & fiConsumedEvent_[snapIdx].
    bool SubmitAsyncPresentPass(id<CAMetalDrawable> drawable,
                                id<MTLRenderPipelineState> pso,
                                MTLLoadAction loadAction,
                                MTLClearColor clearColor,
                                id<MTLTexture> t0,
                                id<MTLTexture> t1,
                                id<MTLTexture> t2,
                                id<MTLTexture> t3,
                                id<MTLTexture> t4,
                                id<MTLBuffer> extraFragBuf1,
                                const void* uniformData,
                                size_t uniformBytes,
                                uint64_t waitFiReadyVal,
                                uint32_t snapIdx,
                                uint64_t& outConsumedVal,
                                const std::atomic<uint64_t>* liveSeqPtr = nullptr,
                                uint64_t expectedSeq = 0) {
        outConsumedVal = 0;
        if (!useMetal4_ || !drawable || !drawable.texture || !pso || !presentQ4_ ||
            snapIdx >= kMaxFiSnapSlots) {
            return false;
        }
        if (liveSeqPtr && liveSeqPtr->load(std::memory_order_acquire) != expectedSeq) {
            return false;
        }
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t ps = asyncPresSlotCursor_ % kRuntimeInFlight;
            asyncPresSlotCursor_ = (ps + 1u) % kRuntimeInFlight;
            dispatch_semaphore_t sem = asyncPresSem_[ps];
            id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)asyncPresAlloc_[ps];
            id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)asyncPresCb_[ps];
            id<MTLBuffer> uBuf = asyncPresUniformBuf_[ps];
            id<MTL4ArgumentTable> vt = (id<MTL4ArgumentTable>)asyncPresVertArgTable_;
            id<MTL4ArgumentTable> ft = (id<MTL4ArgumentTable>)asyncPresFragArgTable_;
            if (!sem || !alloc || !cb || !uBuf || !vt || !ft) return false;

            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            if (liveSeqPtr && liveSeqPtr->load(std::memory_order_acquire) != expectedSeq) {
                dispatch_semaphore_signal(sem);
                return false;
            }

            uint64_t uAddr = 0ull;
            if (uniformData && uniformBytes > 0 && uniformBytes <= uBuf.length) {
                std::memcpy(uBuf.contents, uniformData, uniformBytes);
                uAddr = uBuf.gpuAddress;
            }

            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = loadAction;
            rp.colorAttachments[0].clearColor = clearColor;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;

            id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pso];
            if (uAddr != 0ull) {
                [vt setAddress:uAddr atIndex:0];
                [enc setArgumentTable:vt atStages:MTLRenderStageVertex];
                [ft setAddress:uAddr atIndex:0];
            }
            if (extraFragBuf1) [ft setAddress:extraFragBuf1.gpuAddress atIndex:1];
            id<MTLTexture> fallback = t0 ? t0 : drawable.texture;
            if (fallback) {
                const MTLResourceID fbId = fallback.gpuResourceID;
                [ft setTexture:(t0 ? t0.gpuResourceID : fbId) atIndex:0];
                [ft setTexture:(t1 ? t1.gpuResourceID : fbId) atIndex:1];
                [ft setTexture:(t2 ? t2.gpuResourceID : fbId) atIndex:2];
                [ft setTexture:(t3 ? t3.gpuResourceID : fbId) atIndex:3];
                [ft setTexture:(t4 ? t4.gpuResourceID : fbId) atIndex:4];
            }
            [enc setArgumentTable:ft atStages:MTLRenderStageFragment];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cb endCommandBuffer];

            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                NSError* fbErr = fb.error;
                if (fbErr) {
                    NoteMetal4FeedbackError("async_present", fbErr);
                } else {
                    consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                    const double t0s = fb.GPUStartTime;
                    const double t1s = fb.GPUEndTime;
                    if (t1s > t0s) {
                        const double dtSec = t1s - t0s;
                        const uint64_t ns = uint64_t(dtSec * 1e9);
                        asyncPresGpuNsAccum_.fetch_add(ns, std::memory_order_relaxed);
                        asyncPresGpuCountAccum_.fetch_add(1u, std::memory_order_relaxed);
                        const uint64_t us = uint64_t(dtSec * 1e6);
                        const uint64_t prevUs = asyncPresGpuEmaUs_.load(std::memory_order_relaxed);
                        const uint64_t nextUs = (prevUs == 0ull) ? us : ((prevUs * 7ull + us) >> 3);
                        asyncPresGpuEmaUs_.store(nextUs, std::memory_order_relaxed);
                    }
                }
                asyncPresInFlight_.fetch_sub(1u, std::memory_order_acq_rel);
                dispatch_semaphore_signal(sem);
            }];

            uint64_t consumedVal = 0;
            bool abortedRecycled = false;
            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                if (liveSeqPtr && liveSeqPtr->load(std::memory_order_acquire) != expectedSeq) {
                    abortedRecycled = true;
                } else {
                    CommitResidencyIfDirtyLocked();
                    id<MTL4CommandQueue> pq = (id<MTL4CommandQueue>)presentQ4_;
                    if (waitFiReadyVal > lastWaitedFiReadyVal_ && fiReadyEvent_) {
                        [pq waitForEvent:fiReadyEvent_ value:waitFiReadyVal];
                        lastWaitedFiReadyVal_ = waitFiReadyVal;
                    }
                    [pq waitForDrawable:drawable];
                    asyncPresInFlight_.fetch_add(1u, std::memory_order_acq_rel);
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [pq commit:cbs count:1 options:opts];
                    [pq signalDrawable:drawable];
                    if (fiConsumedEvent_[snapIdx]) {
                        consumedVal = fiConsumedEventVal_[snapIdx].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                        [pq signalEvent:fiConsumedEvent_[snapIdx] value:consumedVal];
                    }
                    asyncPresentHasInFlight_.store(true, std::memory_order_release);
                }
            }
            if (abortedRecycled) {
                dispatch_semaphore_signal(sem);
                return false;
            }
            [drawable present];
            outConsumedVal = consumedVal;
            return true;
        }
#endif
        return false;
    }

    void TakeAsyncPresentGpuStats(double& outTotalMs, uint32_t& outCount) {
        const uint64_t ns = asyncPresGpuNsAccum_.exchange(0ull, std::memory_order_relaxed);
        outCount = asyncPresGpuCountAccum_.exchange(0u, std::memory_order_relaxed);
        outTotalMs = double(ns) * 1e-6;
    }

    uint32_t GetAsyncPresentInFlightCount() const {
        return asyncPresInFlight_.load(std::memory_order_acquire);
    }

    double GetAsyncPresentGpuEmaMs() const {
        return double(asyncPresGpuEmaUs_.load(std::memory_order_relaxed)) * 1e-3;
    }

    // Drain all FIFO commits on presentQ4_ so retired FI textures or layer swaps are 100% hazard-free.
    void WaitAsyncPresentIdle() {
        if (!useMetal4_ || !presentQ4_) return;
        if (!asyncPresentHasInFlight_.exchange(false, std::memory_order_acq_rel)) {
            asyncPresGpuEmaUs_.store(0ull, std::memory_order_relaxed);
            return;
        }
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> opLk(asyncIdleMutex_);
            id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)asyncPresIdleAlloc_;
            id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)asyncPresIdleCb_;
            dispatch_semaphore_t doneSem = asyncPresIdleSem_;
            if (!alloc || !cb || !doneSem) return;
            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            [cb endCommandBuffer];

            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                (void)fb;
                dispatch_semaphore_signal(doneSem);
            }];
            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                CommitResidencyIfDirtyLocked();
                id<MTL4CommandBuffer> cbs[1] = { cb };
                [(id<MTL4CommandQueue>)presentQ4_ commit:cbs count:1 options:opts];
            }
            dispatch_semaphore_wait(doneSem, DISPATCH_TIME_FOREVER);
        }
#endif
        asyncPresGpuEmaUs_.store(0ull, std::memory_order_relaxed);
    }

    // Metal 4 split-CB flush: submit all offscreen work (VRAM + raster + scanout/pre-resolve +
    // MetalFX/post + SMAA + Bloom + FI) to q4_ WITHOUT waitForDrawable: BEFORE [CAMetalLayer nextDrawable]
    // so the GPU executes offscreen passes immediately while the CPU waits for display scanout,
    // and only the lightweight Present pass runs behind waitForDrawable:.
    void FlushOffscreenBeforePresent(bool willEmitMid = false) {
        if (!useMetal4_) return;
        if (frameCbPhase_ == FrameCbPhase::PresentMid || frameCbPhase_ == FrameCbPhase::PresentFinal) {
            return;
        }
        frameCbPhase_ = willEmitMid ? FrameCbPhase::PresentMid : FrameCbPhase::PresentFinal;
        if (!frameCmdOpen_) {
            ClearPendingMainWaitFiSnaps();
            return;
        }
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t waitCount = pendingMainWaitCount_;
            int waitSnap[kMaxPendingMainWaits] = { pendingMainWaitSnapIdx_[0], pendingMainWaitSnapIdx_[1] };
            uint64_t waitVal[kMaxPendingMainWaits] = { pendingMainWaitConsumedVal_[0], pendingMainWaitConsumedVal_[1] };
            ClearPendingMainWaitFiSnaps();
            const uint32_t s = activeSlot_;
            id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)activeCb4_;
            activeCb4_ = nil;
            frameCmdOpen_ = false;
            needConsumerBarrier_ = true;
            frameHadAsyncCommit_ = true;
            [cb endCommandBuffer];

            if (slotFlightActive_) {
                auto& st = slotFlight_[s];
                {
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    st.hadGpuWork = true;
                }
                st.pending.fetch_add(1u, std::memory_order_acq_rel);
            }
            const bool trackFlight = slotFlightActive_;
            NSArray* retireBatch = TakePendingRetireBatch();
            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                NSError* fbErr = fb.error;
                if (trackFlight) {
                    auto& st = slotFlight_[s];
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    if (fbErr) {
                        st.hadError = true;
                        NoteMetal4FeedbackError("offscreen", fbErr);
                    } else {
                        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                        const double t0 = fb.GPUStartTime;
                        const double t1 = fb.GPUEndTime;
                        if (t1 > t0) {
                            st.offscreenGpuMs += (t1 - t0) * 1000.0;
                            if (!st.hasOffTiming) {
                                st.offStartSec = t0;
                                st.offEndSec = t1;
                                st.hasOffTiming = true;
                            } else {
                                if (t0 < st.offStartSec) st.offStartSec = t0;
                                if (t1 > st.offEndSec) st.offEndSec = t1;
                            }
                        }
                    }
                } else if (fbErr) {
                    NoteMetal4FeedbackError("offscreen", fbErr);
                } else {
                    consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                }
                if (retireBatch.count > 0) {
                    RemoveRetiredAllocations(retireBatch);
                }
                if (trackFlight) {
                    ReleaseSlotFlightRef(s);
                }
            }];

            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                CommitResidencyIfDirtyLocked();
                id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
                for (uint32_t wi = 0; wi < waitCount; ++wi) {
                    EmitMainWaitFiSnapConsumedLocked(q, waitSnap[wi], waitVal[wi]);
                }
                id<MTL4CommandBuffer> cbs[1] = { cb };
                [q commit:cbs count:1 options:opts];
            }
        }
#endif
    }

    // Metal 4 / Metal 3 CB 2 flush for Frame Interpolation midpoint drawable:
    // submits & presents Drawable 1 IMMEDIATELY so the GPU + display start scanning
    // the midpoint frame BEFORE acquiring Drawable 2 (native frame in CB 3).
    void FlushPresentMidDrawable() {
        if (useMetal4_) {
            frameCbPhase_ = FrameCbPhase::PresentFinal;
            if (!frameCmdOpen_ || !activeCb4_) {
                for (uint32_t i = 0; i < pendingDrawableCount_; ++i) {
                    pendingDrawables_[i] = nil;
                    pendingDrawableTimes_[i] = 0.0;
                    pendingDrawableMinDurations_[i] = 0.0;
                }
                pendingDrawableCount_ = 0;
                return;
            }
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                const uint32_t s = activeSlot_;
                id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)activeCb4_;
                activeCb4_ = nil;
                frameCmdOpen_ = false;
                needConsumerBarrier_ = true;
                frameHadAsyncCommit_ = true;
                [cb endCommandBuffer];

                id<CAMetalDrawable> drawables[kMaxPendingDrawables] = {};
                double drawableTimes[kMaxPendingDrawables] = {};
                double drawableMinDurs[kMaxPendingDrawables] = {};
                const uint32_t nDrawables = pendingDrawableCount_;
                for (uint32_t i = 0; i < nDrawables; ++i) {
                    drawables[i] = pendingDrawables_[i];
                    drawableTimes[i] = pendingDrawableTimes_[i];
                    drawableMinDurs[i] = pendingDrawableMinDurations_[i];
                    pendingDrawables_[i] = nil;
                    pendingDrawableTimes_[i] = 0.0;
                    pendingDrawableMinDurations_[i] = 0.0;
                }
                pendingDrawableCount_ = 0;

                const bool trackFlight = slotFlightActive_;
                if (trackFlight) {
                    auto& st = slotFlight_[s];
                    {
                        std::lock_guard<std::mutex> lk(st.cbMutex);
                        st.hadGpuWork = true;
                    }
                    st.pending.fetch_add(1u, std::memory_order_acq_rel);
                }

                NSArray* retireBatch = TakePendingRetireBatch();
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                    NSError* fbErr = fb.error;
                    if (trackFlight) {
                        auto& st = slotFlight_[s];
                        std::lock_guard<std::mutex> lk(st.cbMutex);
                        if (fbErr) {
                            st.hadError = true;
                            NoteMetal4FeedbackError("present_mid", fbErr);
                        } else {
                            consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                            const double t0 = fb.GPUStartTime;
                            const double t1 = fb.GPUEndTime;
                            if (t1 > t0) {
                                st.presentGpuMs += (t1 - t0) * 1000.0;
                                if (!st.hasPresTiming) {
                                    st.presStartSec = t0;
                                    st.presEndSec = t1;
                                    st.hasPresTiming = true;
                                } else {
                                    if (t0 < st.presStartSec) st.presStartSec = t0;
                                    if (t1 > st.presEndSec) st.presEndSec = t1;
                                }
                            }
                        }
                    } else if (fbErr) {
                        NoteMetal4FeedbackError("present_mid", fbErr);
                    } else {
                        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                    }
                    if (retireBatch.count > 0) {
                        RemoveRetiredAllocations(retireBatch);
                    }
                    if (trackFlight) {
                        ReleaseSlotFlightRef(s);
                    }
                }];

                {
                    std::lock_guard<std::mutex> lk(commitMutex_);
                    CommitResidencyIfDirtyLocked();
                    id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
                    for (uint32_t i = 0; i < nDrawables; ++i) {
                        [q waitForDrawable:drawables[i]];
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q commit:cbs count:1 options:opts];
                    for (uint32_t i = 0; i < nDrawables; ++i) {
                        [q signalDrawable:drawables[i]];
                    }
                }
                for (uint32_t i = 0; i < nDrawables; ++i) {
#if !TARGET_OS_SIMULATOR
                    if (drawableMinDurs[i] > 0.0) {
                        [drawables[i] presentAfterMinimumDuration:drawableMinDurs[i]];
                    } else
#endif
                    if (drawableTimes[i] > 0.0) {
                        [drawables[i] presentAtTime:drawableTimes[i]];
                    } else {
                        [drawables[i] present];
                    }
                    drawables[i] = nil;
                }
            }
#endif
            return;
        }

        if (frameCmdOpen_ && activeCb3_) {
            id<MTLCommandBuffer> cb = activeCb3_;
            activeCb3_ = nil;
            frameCmdOpen_ = false;
            m3MidCommitted_ = true;
            std::atomic<double>* m3Accum = &m3MidGpuMs_;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
                if (doneCb.GPUEndTime > doneCb.GPUStartTime) {
                    m3Accum->store((doneCb.GPUEndTime - doneCb.GPUStartTime) * 1000.0, std::memory_order_relaxed);
                }
            }];
            [cb commit];
        }
    }

    void QueuePendingDrawable(id<CAMetalDrawable> drawable, double presentAtTime = 0.0) {
        if (!drawable) return;
        if (useMetal4_) {
            if (pendingDrawableCount_ < kMaxPendingDrawables) {
                pendingDrawables_[pendingDrawableCount_] = drawable;
                pendingDrawableTimes_[pendingDrawableCount_] = presentAtTime;
                pendingDrawableMinDurations_[pendingDrawableCount_] = 0.0;
                pendingDrawableCount_++;
            }
        } else if (activeCb3_) {
            if (presentAtTime > 0.0) {
                [activeCb3_ presentDrawable:drawable atTime:presentAtTime];
            } else {
                [activeCb3_ presentDrawable:drawable];
            }
        }
    }

    void QueuePendingDrawableAfterMinDuration(id<CAMetalDrawable> drawable, double minDuration) {
        if (!drawable) return;
        if (useMetal4_) {
            if (pendingDrawableCount_ < kMaxPendingDrawables) {
                pendingDrawables_[pendingDrawableCount_] = drawable;
                pendingDrawableTimes_[pendingDrawableCount_] = 0.0;
                pendingDrawableMinDurations_[pendingDrawableCount_] = minDuration;
                pendingDrawableCount_++;
            }
        } else if (activeCb3_) {
#if !TARGET_OS_SIMULATOR
            if (minDuration > 0.0) {
                [activeCb3_ presentDrawable:drawable afterMinimumDuration:minDuration];
            } else
#endif
            {
                [activeCb3_ presentDrawable:drawable];
            }
        }
    }

    // Commit current frame command buffer synchronously (CPU readback / ring flush / close)
    void CommitFrameSync(double& outGpuMs) {
        outGpuMs = 0.0;
        if (!frameCmdOpen_) return;

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)activeCb4_;
                activeCb4_ = nil;
                frameCmdOpen_ = false;
                frameCbPhase_ = FrameCbPhase::Offscreen;
                needConsumerBarrier_ = false;
                [cb endCommandBuffer];

                NSArray* retireBatch = TakePendingRetireBatch();
                dispatch_semaphore_t doneSem = syncSem_;
                __block double gpuMs = 0.0;
                __block bool hadSyncErr = false;
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                    NSError* fbErr = fb.error;
                    if (fbErr) {
                        hadSyncErr = true;
                        NoteMetal4FeedbackError("sync", fbErr);
                    } else {
                        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                        if (fb.GPUEndTime > fb.GPUStartTime) {
                            gpuMs = (fb.GPUEndTime - fb.GPUStartTime) * 1000.0;
                        }
                    }
                    if (retireBatch.count > 0) {
                        RemoveRetiredAllocations(retireBatch);
                    }
                    dispatch_semaphore_signal(doneSem);
                }];

                {
                    const uint32_t waitCount = pendingMainWaitCount_;
                    int waitSnap[kMaxPendingMainWaits] = { pendingMainWaitSnapIdx_[0], pendingMainWaitSnapIdx_[1] };
                    uint64_t waitVal[kMaxPendingMainWaits] = { pendingMainWaitConsumedVal_[0], pendingMainWaitConsumedVal_[1] };
                    ClearPendingMainWaitFiSnaps();
                    std::lock_guard<std::mutex> lk(commitMutex_);
                    CommitResidencyIfDirtyLocked();
                    id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
                    for (uint32_t wi = 0; wi < waitCount; ++wi) {
                        EmitMainWaitFiSnapConsumedLocked(q, waitSnap[wi], waitVal[wi]);
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q commit:cbs count:1 options:opts];
                }
                dispatch_semaphore_wait(doneSem, DISPATCH_TIME_FOREVER);
                ResolveSlotTimestampsIntoSyncAccumLocked(activeSlot_, !hadSyncErr);
                outGpuMs = gpuMs;
                uniformCursor_ = 0;
                return;
            }
#endif
            return;
        }

        id<MTLCommandBuffer> cb = activeCb3_;
        activeCb3_ = nil;
        frameCmdOpen_ = false;
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.GPUEndTime > cb.GPUStartTime) {
            outGpuMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
        }
    }

    // Commit current frame command buffer asynchronously & present any queued drawables.
    // Returns true iff any GPU command buffer was submitted for this slot (slotSem will be signaled
    // once all CBs for the slot finish).
    bool CommitFrameAsync(dispatch_semaphore_t slotSem,
                          bool releaseSlot,
                          double midGpuMs,
                          std::atomic<double>* lastGpuMsOut,
                          std::atomic<double>* extraGpuMsOut = nullptr) {
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                const uint32_t s = activeSlot_;
                const bool wasPresentCb = (frameCbPhase_ == FrameCbPhase::PresentMid ||
                                           frameCbPhase_ == FrameCbPhase::PresentFinal);
                const bool hasOpenCb = frameCmdOpen_ && (activeCb4_ != nil);

                // Snapshot hardware timestamp spans for this slot before dropping CPU ref
                GpuPassCommitSnapshot tsSnap{};
                tsSnap.slotIndex = s;
                tsSnap.tsUsed = slotTsCursor_[s];
                tsSnap.spanCount = slotSpanCount_[s];
                tsSnap.overflowed = slotSpanOverflow_[s];
                if (tsSnap.spanCount > 0) {
                    std::memcpy(tsSnap.spans, slotSpans_[s], tsSnap.spanCount * sizeof(GpuPassSpan));
                }
                std::memcpy(tsSnap.syncStageMs, slotSyncStageMs_[s], sizeof(tsSnap.syncStageMs));
                slotTsCursor_[s] = 0;
                slotSpanCount_[s] = 0;
                slotSpanOverflow_[s] = false;
                std::memset(slotSyncStageMs_[s], 0, sizeof(slotSyncStageMs_[s]));
                activeGpuSpanOpen_ = false;

                if (slotFlightActive_) {
                    auto& st = slotFlight_[s];
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    st.sem = slotSem;
                    st.releaseSem = releaseSlot;
                    st.midGpuMs = midGpuMs;
                    if (midGpuMs > 0.0) {
                        st.hadGpuWork = true;
                    }
                    st.lastGpuMsOut = lastGpuMsOut;
                    st.extraGpuMsOut = extraGpuMsOut;
                    st.tsSnap = tsSnap;
                    st.hasTsSnap = true;
                    st.tsHeap = tsHeap_[s];
                    st.tsFreq = timestampFreq_;
                }

                if (hasOpenCb) {
                    id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)activeCb4_;
                    activeCb4_ = nil;
                    frameCmdOpen_ = false;
                    frameCbPhase_ = FrameCbPhase::Offscreen;
                    needConsumerBarrier_ = false;
                    frameHadAsyncCommit_ = true;
                    [cb endCommandBuffer];

                    id<CAMetalDrawable> drawables[kMaxPendingDrawables] = {};
                    double drawableTimes[kMaxPendingDrawables] = {};
                    double drawableMinDurs[kMaxPendingDrawables] = {};
                    const uint32_t nDrawables = pendingDrawableCount_;
                    for (uint32_t i = 0; i < nDrawables; ++i) {
                        drawables[i] = pendingDrawables_[i];
                        drawableTimes[i] = pendingDrawableTimes_[i];
                        drawableMinDurs[i] = pendingDrawableMinDurations_[i];
                        pendingDrawables_[i] = nil;
                        pendingDrawableTimes_[i] = 0.0;
                        pendingDrawableMinDurations_[i] = 0.0;
                    }
                    pendingDrawableCount_ = 0;

                    const bool isPresentCommit = wasPresentCb || (nDrawables > 0);
                    const bool trackFlight = slotFlightActive_;
                    if (trackFlight) {
                        auto& st = slotFlight_[s];
                        {
                            std::lock_guard<std::mutex> lk(st.cbMutex);
                            st.hadGpuWork = true;
                        }
                        st.pending.fetch_add(1u, std::memory_order_acq_rel);
                    }

                    NSArray* retireBatch = TakePendingRetireBatch();
                    MTL4CommitOptions* opts = [MTL4CommitOptions new];
                    [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                        NSError* fbErr = fb.error;
                        if (trackFlight) {
                            auto& st = slotFlight_[s];
                            std::lock_guard<std::mutex> lk(st.cbMutex);
                            if (fbErr) {
                                st.hadError = true;
                                NoteMetal4FeedbackError(isPresentCommit ? "present" : "async", fbErr);
                            } else {
                                consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                                const double t0 = fb.GPUStartTime;
                                const double t1 = fb.GPUEndTime;
                                if (t1 > t0) {
                                    const double durMs = (t1 - t0) * 1000.0;
                                    if (isPresentCommit) {
                                        st.presentGpuMs += durMs;
                                        if (!st.hasPresTiming) {
                                            st.presStartSec = t0;
                                            st.presEndSec = t1;
                                            st.hasPresTiming = true;
                                        } else {
                                            if (t0 < st.presStartSec) st.presStartSec = t0;
                                            if (t1 > st.presEndSec) st.presEndSec = t1;
                                        }
                                    } else {
                                        st.offscreenGpuMs += durMs;
                                        if (!st.hasOffTiming) {
                                            st.offStartSec = t0;
                                            st.offEndSec = t1;
                                            st.hasOffTiming = true;
                                        } else {
                                            if (t0 < st.offStartSec) st.offStartSec = t0;
                                            if (t1 > st.offEndSec) st.offEndSec = t1;
                                        }
                                    }
                                }
                            }
                        } else if (fbErr) {
                            NoteMetal4FeedbackError(isPresentCommit ? "present" : "async", fbErr);
                        } else {
                            consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                        }
                        if (retireBatch.count > 0) {
                            RemoveRetiredAllocations(retireBatch);
                        }
                        if (trackFlight) {
                            ReleaseSlotFlightRef(s);
                        } else if (releaseSlot && slotSem) {
                            dispatch_semaphore_signal(slotSem);
                        }
                    }];

                    {
                        const uint32_t waitCount = pendingMainWaitCount_;
                        int waitSnap[kMaxPendingMainWaits] = { pendingMainWaitSnapIdx_[0], pendingMainWaitSnapIdx_[1] };
                        uint64_t waitVal[kMaxPendingMainWaits] = { pendingMainWaitConsumedVal_[0], pendingMainWaitConsumedVal_[1] };
                        ClearPendingMainWaitFiSnaps();
                        std::lock_guard<std::mutex> lk(commitMutex_);
                        CommitResidencyIfDirtyLocked();
                        id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
                        for (uint32_t wi = 0; wi < waitCount; ++wi) {
                            EmitMainWaitFiSnapConsumedLocked(q, waitSnap[wi], waitVal[wi]);
                        }
                        for (uint32_t i = 0; i < nDrawables; ++i) {
                            [q waitForDrawable:drawables[i]];
                        }
                        id<MTL4CommandBuffer> cbs[1] = { cb };
                        [q commit:cbs count:1 options:opts];
                        for (uint32_t i = 0; i < nDrawables; ++i) {
                            [q signalDrawable:drawables[i]];
                        }
                    }
                    for (uint32_t i = 0; i < nDrawables; ++i) {
#if !TARGET_OS_SIMULATOR
                        if (drawableMinDurs[i] > 0.0) {
                            [drawables[i] presentAfterMinimumDuration:drawableMinDurs[i]];
                        } else
#endif
                        if (drawableTimes[i] > 0.0) {
                            [drawables[i] presentAtTime:drawableTimes[i]];
                        } else {
                            [drawables[i] present];
                        }
                        drawables[i] = nil;
                    }
                } else {
                    // Release any queued drawables defensively if CB never opened
                    for (uint32_t i = 0; i < pendingDrawableCount_; ++i) {
                        pendingDrawables_[i] = nil;
                        pendingDrawableTimes_[i] = 0.0;
                        pendingDrawableMinDurations_[i] = 0.0;
                    }
                    pendingDrawableCount_ = 0;
                    frameCbPhase_ = FrameCbPhase::Offscreen;
                    needConsumerBarrier_ = false;
                }

                const bool hadAsync = frameHadAsyncCommit_;
                frameHadAsyncCommit_ = false;
                if (slotFlightActive_) {
                    slotFlightActive_ = false;
                    ReleaseSlotFlightRef(s);
                } else if (!hasOpenCb && releaseSlot && slotSem) {
                    dispatch_semaphore_signal(slotSem);
                }
                return hadAsync;
            }
#endif
            if (releaseSlot && slotSem) {
                dispatch_semaphore_signal(slotSem);
            }
            return false;
        }

        const bool hadM3Mid = m3MidCommitted_;
        m3MidCommitted_ = false;
        if (!frameCmdOpen_ && hadM3Mid) {
            // Ensure a trailing CB3 runs on serial queue3_ so slotSem never signals before CB 2 finishes
            EnsureFrameCommandBuffer();
        }
        if (!frameCmdOpen_) {
            if (releaseSlot && slotSem) {
                dispatch_semaphore_signal(slotSem);
            }
            return false;
        }

        id<MTLCommandBuffer> cb = activeCb3_;
        activeCb3_ = nil;
        frameCmdOpen_ = false;
        if (!cb) {
            if (releaseSlot && slotSem) {
                dispatch_semaphore_signal(slotSem);
            }
            return false;
        }
        std::atomic<double>* m3MidPtr = hadM3Mid ? &m3MidGpuMs_ : nullptr;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
            double totalGpu = midGpuMs + (m3MidPtr ? m3MidPtr->exchange(0.0, std::memory_order_relaxed) : 0.0);
            if (doneCb.GPUEndTime > doneCb.GPUStartTime) {
                totalGpu += (doneCb.GPUEndTime - doneCb.GPUStartTime) * 1000.0;
            }
            if (totalGpu > 0.0) {
                if (lastGpuMsOut) {
                    lastGpuMsOut->store(totalGpu, std::memory_order_relaxed);
                }
                if (extraGpuMsOut) {
                    extraGpuMsOut->store(totalGpu, std::memory_order_relaxed);
                }
            }
            if (releaseSlot && slotSem) {
                dispatch_semaphore_signal(slotSem);
            }
        }];
        [cb commit];
        return true;
    }

    // Drain any open work & wait for all in-flight FIFO Metal 4 commits before teardown
    void WaitIdleSync() {
        WaitAsyncPresentIdle();
        ClearPendingMainWaitFiSnaps();
        double dummyMs = 0.0;
        if (frameCmdOpen_) {
            CommitFrameSync(dummyMs);
        }
        if (!useMetal4_) return;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> opLk(syncOpMutex_);
            id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)syncAlloc_;
            id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)syncCb_;
            if (!alloc || !cb || !q4_) return;
            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            [cb endCommandBuffer];

            NSArray* retireBatch = TakePendingRetireBatch();
            dispatch_semaphore_t doneSem = syncOpSem_;
            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                (void)fb;
                if (retireBatch.count > 0) {
                    RemoveRetiredAllocations(retireBatch);
                }
                dispatch_semaphore_signal(doneSem);
            }];
            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                CommitResidencyIfDirtyLocked();
                id<MTL4CommandBuffer> cbs[1] = { cb };
                [(id<MTL4CommandQueue>)q4_ commit:cbs count:1 options:opts];
            }
            dispatch_semaphore_wait(doneSem, DISPATCH_TIME_FOREVER);
        }
#endif
        if (slotFlightActive_) {
            const uint32_t s = activeSlot_;
            slotFlightActive_ = false;
            ReleaseSlotFlightRef(s);
        }
        frameCbPhase_ = FrameCbPhase::Offscreen;
        frameHadAsyncCommit_ = false;
        nextSlotNeedsConsumerBarrier_ = false;
    }

    // ------------------------------------------------------------------------
    // Cross-Queue MTLSharedEvent Bridge for Optional Metal 3 NeoSlangRenderer
    // ------------------------------------------------------------------------

    bool RunSlangBridgePass(NeoBeetleMetalSlangHookFn hookFn,
                            void* userData,
                            id<MTLTexture> srcTex,
                            id<MTLTexture> dstTex,
                            uint32_t frameIndex) {
        if (!hookFn || !srcTex || !dstTex) return false;
        if (!EnsureFrameCommandBuffer()) return false;

        if (!useMetal4_) {
            return hookFn(userData, (__bridge void*)device_, (__bridge void*)activeCb3_,
                          (__bridge void*)srcTex, (__bridge void*)dstTex, frameIndex) != 0;
        }

#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTLCommandQueue> q3 = EnsureQueue3();
            if (!q3 || !bridgeEvent_ || !q4_) return false;

            // 1. Submit all Metal 4 passes encoded so far on q4 and signal bridgeEvent=v1
            const uint32_t s = activeSlot_;
            id<MTL4CommandBuffer> primaryCb = (id<MTL4CommandBuffer>)activeCb4_;
            activeCb4_ = nil;
            frameCmdOpen_ = false;
            frameCbPhase_ = FrameCbPhase::OffscreenCont; // Never reset primary slotAlloc_[s] while primaryCb is in flight
            frameHadAsyncCommit_ = true;
            [primaryCb endCommandBuffer];

            const bool trackFlight = slotFlightActive_;
            if (trackFlight) {
                auto& st = slotFlight_[s];
                {
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    st.hadGpuWork = true;
                }
                st.pending.fetch_add(1u, std::memory_order_acq_rel);
            }

            const uint64_t v1 = bridgeEventVal_.fetch_add(2u, std::memory_order_relaxed) + 1u;
            const uint64_t v2 = v1 + 1u;
            NSArray* retireBatch = TakePendingRetireBatch();
            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                NSError* fbErr = fb.error;
                if (trackFlight) {
                    auto& st = slotFlight_[s];
                    std::lock_guard<std::mutex> lk(st.cbMutex);
                    if (fbErr) {
                        st.hadError = true;
                        NoteMetal4FeedbackError("slang_pre", fbErr);
                    } else {
                        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
                        const double t0 = fb.GPUStartTime;
                        const double t1 = fb.GPUEndTime;
                        if (t1 > t0) {
                            st.offscreenGpuMs += (t1 - t0) * 1000.0;
                            if (!st.hasOffTiming) {
                                st.offStartSec = t0;
                                st.offEndSec = t1;
                                st.hasOffTiming = true;
                            } else {
                                if (t0 < st.offStartSec) st.offStartSec = t0;
                                if (t1 > st.offEndSec) st.offEndSec = t1;
                            }
                        }
                    }
                } else if (fbErr) {
                    NoteMetal4FeedbackError("slang_pre", fbErr);
                }
                if (retireBatch.count > 0) {
                    RemoveRetiredAllocations(retireBatch);
                }
                if (trackFlight) {
                    ReleaseSlotFlightRef(s);
                }
            }];

            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                CommitResidencyIfDirtyLocked();
                id<MTL4CommandQueue> q = (id<MTL4CommandQueue>)q4_;
                id<MTL4CommandBuffer> cbs[1] = { primaryCb };
                [q commit:cbs count:1 options:opts];
                [q signalEvent:bridgeEvent_ value:v1];
            }

            // 2. Run NeoSlangRenderer on Metal 3 command buffer synchronized via MTLSharedEvent
            id<MTLCommandBuffer> cb3 = [q3 commandBuffer];
            if (!cb3) return false;
            [cb3 encodeWaitForEvent:bridgeEvent_ value:v1];
            const int handled = hookFn(userData, (__bridge void*)device_, (__bridge void*)cb3,
                                       (__bridge void*)srcTex, (__bridge void*)dstTex, frameIndex);
            [cb3 encodeSignalEvent:bridgeEvent_ value:v2];
            [cb3 commit];

            // 3. Make Metal 4 queue wait for v2 and open continuation CB (never resets primary alloc!)
            {
                std::lock_guard<std::mutex> lk(commitMutex_);
                [(id<MTL4CommandQueue>)q4_ waitForEvent:bridgeEvent_ value:v2];
            }
            needConsumerBarrier_ = true;
            EnsureFrameCommandBuffer();
            return handled != 0;
        }
#endif
        return false;
    }

    // ------------------------------------------------------------------------
    // Unified Metal 4 / Metal 3 Encoding Primitives (Frame Thread)
    // ------------------------------------------------------------------------

    void EncodeClearTexture(id<MTLTexture> tex, MTLClearColor color, bool isDisplayDrawable = false) {
        if (!tex || !EnsureFrameCommandBuffer()) return;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                rp.colorAttachments[0].texture = tex;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = color;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> enc =
                    [(id<MTL4CommandBuffer>)activeCb4_ renderCommandEncoderWithDescriptor:rp];
                if (!isDisplayDrawable) {
                    [enc barrierAfterStages:MTLStageFragment
                          beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                          visibilityOptions:MTL4VisibilityOptionDevice];
                }
                [enc endEncoding];
                return;
            }
#endif
            return;
        }

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = color;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [activeCb3_ renderCommandEncoderWithDescriptor:rp];
        [enc endEncoding];
    }

    void EncodeCopyBuffersToTexture(const BufferToTexCopyItem* items, size_t count, id<MTLTexture> dstTex) {
        if (!items || count == 0 || !dstTex || !EnsureFrameCommandBuffer()) return;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:(MTLStageBlit | MTLStageDispatch)
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                size_t barrierStart = 0;
                for (size_t i = 0; i < count; ++i) {
                    const auto& b = items[i];
                    if (!b.srcBuf || b.w == 0 || b.h == 0) continue;
                    bool overlapsPrior = false;
                    for (size_t j = barrierStart; j < i; ++j) {
                        const auto& p = items[j];
                        if (!p.srcBuf || p.w == 0 || p.h == 0) continue;
                        if (b.dstX < (p.dstX + p.w) && (b.dstX + b.w) > p.dstX &&
                            b.dstY < (p.dstY + p.h) && (b.dstY + b.h) > p.dstY) {
                            overlapsPrior = true;
                            break;
                        }
                    }
                    if (overlapsPrior) {
                        [ce barrierAfterEncoderStages:MTLStageBlit
                                  beforeEncoderStages:MTLStageBlit
                                    visibilityOptions:MTL4VisibilityOptionDevice];
                        barrierStart = i;
                    }
                    [ce copyFromBuffer:b.srcBuf
                          sourceOffset:b.srcOffset
                     sourceBytesPerRow:b.bytesPerRow
                   sourceBytesPerImage:size_t(b.bytesPerRow) * size_t(b.h)
                            sourceSize:MTLSizeMake(b.w, b.h, 1)
                             toTexture:dstTex
                      destinationSlice:0
                      destinationLevel:0
                     destinationOrigin:MTLOriginMake(b.dstX, b.dstY, 0)];
                }
                [ce barrierAfterStages:MTLStageBlit
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        id<MTLBlitCommandEncoder> blit = [activeCb3_ blitCommandEncoder];
        for (size_t i = 0; i < count; ++i) {
            const auto& b = items[i];
            if (!b.srcBuf || b.w == 0 || b.h == 0) continue;
            [blit copyFromBuffer:b.srcBuf
                    sourceOffset:b.srcOffset
               sourceBytesPerRow:b.bytesPerRow
             sourceBytesPerImage:size_t(b.bytesPerRow) * size_t(b.h)
                      sourceSize:MTLSizeMake(b.w, b.h, 1)
                       toTexture:dstTex
                destinationSlice:0
                destinationLevel:0
               destinationOrigin:MTLOriginMake(b.dstX, b.dstY, 0)];
        }
        [blit endEncoding];
    }

    void EncodeCopyTextureToTexture(id<MTLTexture> srcTex, id<MTLTexture> dstTex,
                                    const TexToTexCopyItem* items, size_t count) {
        if (!srcTex || !dstTex || !items || count == 0 || !EnsureFrameCommandBuffer()) return;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:(MTLStageBlit | MTLStageDispatch)
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                for (size_t i = 0; i < count; ++i) {
                    const auto& c = items[i];
                    if (c.w == 0 || c.h == 0) continue;
                    [ce copyFromTexture:srcTex
                            sourceSlice:0
                            sourceLevel:0
                           sourceOrigin:MTLOriginMake(c.srcX, c.srcY, 0)
                             sourceSize:MTLSizeMake(c.w, c.h, 1)
                              toTexture:dstTex
                       destinationSlice:0
                       destinationLevel:0
                      destinationOrigin:MTLOriginMake(c.dstX, c.dstY, 0)];
                }
                [ce barrierAfterStages:MTLStageBlit
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        id<MTLBlitCommandEncoder> blit = [activeCb3_ blitCommandEncoder];
        for (size_t i = 0; i < count; ++i) {
            const auto& c = items[i];
            if (c.w == 0 || c.h == 0) continue;
            [blit copyFromTexture:srcTex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(c.srcX, c.srcY, 0)
                       sourceSize:MTLSizeMake(c.w, c.h, 1)
                        toTexture:dstTex
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(c.dstX, c.dstY, 0)];
        }
        [blit endEncoding];
    }

    void EncodeCopyTextureToBuffer(id<MTLTexture> srcTex, id<MTLBuffer> dstBuf,
                                   const TexToBufCopyItem* items, size_t count) {
        if (!srcTex || !dstBuf || !items || count == 0 || !EnsureFrameCommandBuffer()) return;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:MTLStageBlit
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                for (size_t i = 0; i < count; ++i) {
                    const auto& c = items[i];
                    if (c.w == 0 || c.h == 0) continue;
                    [ce copyFromTexture:srcTex
                            sourceSlice:0
                            sourceLevel:0
                           sourceOrigin:MTLOriginMake(c.srcX, c.srcY, 0)
                             sourceSize:MTLSizeMake(c.w, c.h, 1)
                               toBuffer:dstBuf
                      destinationOffset:c.dstOffset
                 destinationBytesPerRow:c.dstBytesPerRow
               destinationBytesPerImage:size_t(c.dstBytesPerRow) * size_t(c.h)];
                }
                [ce barrierAfterStages:MTLStageBlit
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        id<MTLBlitCommandEncoder> blit = [activeCb3_ blitCommandEncoder];
        for (size_t i = 0; i < count; ++i) {
            const auto& c = items[i];
            if (c.w == 0 || c.h == 0) continue;
            [blit copyFromTexture:srcTex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(c.srcX, c.srcY, 0)
                       sourceSize:MTLSizeMake(c.w, c.h, 1)
                         toBuffer:dstBuf
                destinationOffset:c.dstOffset
           destinationBytesPerRow:c.dstBytesPerRow
         destinationBytesPerImage:size_t(c.dstBytesPerRow) * size_t(c.h)];
        }
        [blit endEncoding];
    }

    void EncodeGenerateMipmaps(id<MTLTexture> tex) {
        if (!tex || tex.mipmapLevelCount <= 1 || !EnsureFrameCommandBuffer()) return;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                [ce generateMipmapsForTexture:tex];
                [ce barrierAfterStages:MTLStageBlit
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }
        id<MTLBlitCommandEncoder> blit = [activeCb3_ blitCommandEncoder];
        [blit generateMipmapsForTexture:tex];
        [blit endEncoding];
    }

    // Fused Metal 4 single-encoder Buffer->ScratchTex copy + intra-encoder barrier + Compute!
    void EncodeFusedBufferCopyAndCompute(const BufferToTexCopyItem* copies, size_t copyCount,
                                         id<MTLTexture> scratchTex,
                                         id<MTLComputePipelineState> pso,
                                         id<MTLTexture> t0, id<MTLTexture> t1,
                                         const void* uniformData, size_t uniformBytes,
                                         uint32_t gridW, uint32_t gridH) {
        if (!copies || copyCount == 0 || !scratchTex || !pso || !EnsureFrameCommandBuffer()) return;
        const MTLSize tg = MTLSizeMake(8, 8, 1);
        const MTLSize groups = MTLSizeMake((gridW + 7u) / 8u, (gridH + 7u) / 8u, 1);

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:(MTLStageBlit | MTLStageDispatch)
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                for (size_t i = 0; i < copyCount; ++i) {
                    const auto& b = copies[i];
                    if (!b.srcBuf || b.w == 0 || b.h == 0) continue;
                    [ce copyFromBuffer:b.srcBuf
                          sourceOffset:b.srcOffset
                     sourceBytesPerRow:b.bytesPerRow
                   sourceBytesPerImage:size_t(b.bytesPerRow) * size_t(b.h)
                            sourceSize:MTLSizeMake(b.w, b.h, 1)
                             toTexture:scratchTex
                      destinationSlice:0
                      destinationLevel:0
                     destinationOrigin:MTLOriginMake(b.dstX, b.dstY, 0)];
                }
                [ce barrierAfterEncoderStages:MTLStageBlit
                          beforeEncoderStages:MTLStageDispatch
                            visibilityOptions:MTL4VisibilityOptionDevice];

                id<MTL4ArgumentTable> ct = (id<MTL4ArgumentTable>)compArgTable_;
                if (t0) [ct setTexture:t0.gpuResourceID atIndex:0];
                if (t1) [ct setTexture:t1.gpuResourceID atIndex:1];
                if (uniformData && uniformBytes > 0) {
                    [ct setAddress:AllocUniform(uniformData, uniformBytes) atIndex:0];
                }
                [ce setArgumentTable:ct];
                [ce setComputePipelineState:pso];
                [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                [ce barrierAfterStages:(MTLStageBlit | MTLStageDispatch)
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        EncodeCopyBuffersToTexture(copies, copyCount, scratchTex);
        EncodeComputeDispatch(pso, t0, t1, nil, uniformData, uniformBytes, nil, gridW, gridH);
    }

    // Fused Metal 4 single-encoder Tex->ScratchTex copy + intra-encoder barrier + Compute!
    void EncodeFusedTexCopyAndCompute(id<MTLTexture> srcTex, id<MTLTexture> scratchTex,
                                      const TexToTexCopyItem* copies, size_t copyCount,
                                      id<MTLComputePipelineState> pso,
                                      id<MTLTexture> t0, id<MTLTexture> t1,
                                      const void* uniformData, size_t uniformBytes,
                                      uint32_t gridW, uint32_t gridH) {
        if (!srcTex || !scratchTex || !copies || copyCount == 0 || !pso || !EnsureFrameCommandBuffer()) return;
        const MTLSize tg = MTLSizeMake(8, 8, 1);
        const MTLSize groups = MTLSizeMake((gridW + 7u) / 8u, (gridH + 7u) / 8u, 1);

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:(MTLStageBlit | MTLStageDispatch)
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                for (size_t i = 0; i < copyCount; ++i) {
                    const auto& c = copies[i];
                    if (c.w == 0 || c.h == 0) continue;
                    [ce copyFromTexture:srcTex
                            sourceSlice:0
                            sourceLevel:0
                           sourceOrigin:MTLOriginMake(c.srcX, c.srcY, 0)
                             sourceSize:MTLSizeMake(c.w, c.h, 1)
                              toTexture:scratchTex
                       destinationSlice:0
                       destinationLevel:0
                      destinationOrigin:MTLOriginMake(c.dstX, c.dstY, 0)];
                }
                [ce barrierAfterEncoderStages:MTLStageBlit
                          beforeEncoderStages:MTLStageDispatch
                            visibilityOptions:MTL4VisibilityOptionDevice];

                id<MTL4ArgumentTable> ct = (id<MTL4ArgumentTable>)compArgTable_;
                if (t0) [ct setTexture:t0.gpuResourceID atIndex:0];
                if (t1) [ct setTexture:t1.gpuResourceID atIndex:1];
                if (uniformData && uniformBytes > 0) {
                    [ct setAddress:AllocUniform(uniformData, uniformBytes) atIndex:0];
                }
                [ce setArgumentTable:ct];
                [ce setComputePipelineState:pso];
                [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                [ce barrierAfterStages:(MTLStageBlit | MTLStageDispatch)
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        EncodeCopyTextureToTexture(srcTex, scratchTex, copies, copyCount);
        EncodeComputeDispatch(pso, t0, t1, nil, uniformData, uniformBytes, nil, gridW, gridH);
    }

    void EncodeComputeDispatch(id<MTLComputePipelineState> pso,
                               id<MTLTexture> t0,
                               id<MTLTexture> t1,
                               id<MTLTexture> t2,
                               const void* uniformData,
                               size_t uniformBytes,
                               id<MTLBuffer> directBuf0,
                               uint32_t gridW,
                               uint32_t gridH,
                               uint32_t tgW = 8u,
                               uint32_t tgH = 8u) {
        if (!pso || gridW == 0 || gridH == 0 || !EnsureFrameCommandBuffer()) return;
        const MTLSize tg = MTLSizeMake(tgW, tgH, 1);
        const MTLSize groups = MTLSizeMake((gridW + tgW - 1u) / tgW, (gridH + tgH - 1u) / tgH, 1);

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:MTLStageDispatch
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                id<MTL4ArgumentTable> ct = (id<MTL4ArgumentTable>)compArgTable_;
                if (t0) [ct setTexture:t0.gpuResourceID atIndex:0];
                if (t1) [ct setTexture:t1.gpuResourceID atIndex:1];
                if (t2) [ct setTexture:t2.gpuResourceID atIndex:2];
                if (directBuf0) {
                    [ct setAddress:directBuf0.gpuAddress atIndex:0];
                } else if (uniformData && uniformBytes > 0) {
                    [ct setAddress:AllocUniform(uniformData, uniformBytes) atIndex:0];
                }
                [ce setArgumentTable:ct];
                [ce setComputePipelineState:pso];
                [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                [ce barrierAfterStages:MTLStageDispatch
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        id<MTLComputeCommandEncoder> ce = [activeCb3_ computeCommandEncoder];
        [ce setComputePipelineState:pso];
        if (t0) [ce setTexture:t0 atIndex:0];
        if (t1) [ce setTexture:t1 atIndex:1];
        if (t2) [ce setTexture:t2 atIndex:2];
        if (directBuf0) {
            [ce setBuffer:directBuf0 offset:0 atIndex:0];
        } else if (uniformData && uniformBytes > 0) {
            [ce setBytes:uniformData length:uniformBytes atIndex:0];
        }
        [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
        [ce endEncoding];
    }

    struct ComputeDispatchItem {
        const void* uniformData = nullptr;
        size_t uniformBytes = 0;
        uint32_t gridW = 0;
        uint32_t gridH = 0;
    };

    // Single-encoder batched compute dispatch (1 encoder + 1 trailing barrier for all rects!)
    void EncodeComputeDispatchBatch(id<MTLComputePipelineState> pso,
                                    id<MTLTexture> t0,
                                    id<MTLTexture> t1,
                                    id<MTLTexture> t2,
                                    const ComputeDispatchItem* items,
                                    size_t count,
                                    uint32_t tgW = 8u,
                                    uint32_t tgH = 8u) {
        if (!pso || !items || count == 0 || !EnsureFrameCommandBuffer()) return;
        const MTLSize tg = MTLSizeMake(tgW, tgH, 1);

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:MTLStageDispatch
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                id<MTL4ArgumentTable> ct = (id<MTL4ArgumentTable>)compArgTable_;
                if (t0) [ct setTexture:t0.gpuResourceID atIndex:0];
                if (t1) [ct setTexture:t1.gpuResourceID atIndex:1];
                if (t2) [ct setTexture:t2.gpuResourceID atIndex:2];
                [ce setArgumentTable:ct];
                [ce setComputePipelineState:pso];
                for (size_t i = 0; i < count; ++i) {
                    const auto& it = items[i];
                    if (it.gridW == 0 || it.gridH == 0) continue;
                    if (it.uniformData && it.uniformBytes > 0) {
                        [ct setAddress:AllocUniform(it.uniformData, it.uniformBytes) atIndex:0];
                    }
                    const MTLSize groups = MTLSizeMake((it.gridW + tgW - 1u) / tgW,
                                                       (it.gridH + tgH - 1u) / tgH, 1);
                    [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                }
                [ce barrierAfterStages:MTLStageDispatch
                     beforeQueueStages:(MTLStageVertex | MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        id<MTLComputeCommandEncoder> ce = [activeCb3_ computeCommandEncoder];
        [ce setComputePipelineState:pso];
        if (t0) [ce setTexture:t0 atIndex:0];
        if (t1) [ce setTexture:t1 atIndex:1];
        if (t2) [ce setTexture:t2 atIndex:2];
        for (size_t i = 0; i < count; ++i) {
            const auto& it = items[i];
            if (it.gridW == 0 || it.gridH == 0) continue;
            if (it.uniformData && it.uniformBytes > 0) {
                [ce setBytes:it.uniformData length:it.uniformBytes atIndex:0];
            }
            const MTLSize groups = MTLSizeMake((it.gridW + tgW - 1u) / tgW,
                                               (it.gridH + tgH - 1u) / tgH, 1);
            [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
        }
        [ce endEncoding];
    }

    void EncodeFullscreenPass(id<MTLRenderPipelineState> pso,
                              id<MTLTexture> dst,
                              MTLLoadAction loadAction,
                              MTLClearColor clearColor,
                              id<MTLTexture> t0,
                              id<MTLTexture> t1,
                              id<MTLTexture> t2,
                              const void* uniformData,
                              size_t uniformBytes,
                              bool bindVertexUniform,
                              MTLPrimitiveType primType,
                              uint32_t vertCount,
                              bool isFinalDrawable,
                              id<MTLBuffer> extraFragBuf1 = nil,
                              id<MTLTexture> t3 = nil,
                              id<MTLTexture> t4 = nil) {
        if (!pso || !dst || !EnsureFrameCommandBuffer()) return;

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                rp.colorAttachments[0].texture = dst;
                rp.colorAttachments[0].loadAction = loadAction;
                rp.colorAttachments[0].clearColor = clearColor;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;

                id<MTL4RenderCommandEncoder> enc =
                    [(id<MTL4CommandBuffer>)activeCb4_ renderCommandEncoderWithDescriptor:rp];
                if (needConsumerBarrier_) {
                    [enc barrierAfterQueueStages:MTLStageAll
                                    beforeStages:(MTLStageVertex | MTLStageFragment)
                               visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                [enc setRenderPipelineState:pso];

                const uint64_t uAddr = (uniformData && uniformBytes > 0)
                                           ? AllocUniform(uniformData, uniformBytes)
                                           : 0ull;
                id<MTL4ArgumentTable> vt = (id<MTL4ArgumentTable>)vertArgTable_;
                id<MTL4ArgumentTable> ft = (id<MTL4ArgumentTable>)fragArgTable_;
                if (bindVertexUniform && uAddr != 0ull) {
                    [vt setAddress:uAddr atIndex:0];
                    [enc setArgumentTable:vt atStages:MTLRenderStageVertex];
                }
                if (uAddr != 0ull) [ft setAddress:uAddr atIndex:0];
                if (extraFragBuf1) [ft setAddress:extraFragBuf1.gpuAddress atIndex:1];
                if (t0) [ft setTexture:t0.gpuResourceID atIndex:0];
                if (t1) [ft setTexture:t1.gpuResourceID atIndex:1];
                if (t2) [ft setTexture:t2.gpuResourceID atIndex:2];
                if (t3) [ft setTexture:t3.gpuResourceID atIndex:3];
                if (t4) [ft setTexture:t4.gpuResourceID atIndex:4];
                [enc setArgumentTable:ft atStages:MTLRenderStageFragment];

                [enc drawPrimitives:primType vertexStart:0 vertexCount:vertCount];
                if (!isFinalDrawable) {
                    // None of our vertex shaders (psx_quad_vert / psx_present_vert / psx_vert_main)
                    // sample textures or GPU-written buffers; omitting MTLStageVertex lets TBDR
                    // overlap vertex/tiling setup of pass N+1 with fragment shading of pass N.
                    [enc barrierAfterStages:MTLStageFragment
                          beforeQueueStages:(MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                          visibilityOptions:MTL4VisibilityOptionDevice];
                }
                [enc endEncoding];
                return;
            }
#endif
            return;
        }

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = loadAction;
        rp.colorAttachments[0].clearColor = clearColor;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [activeCb3_ renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pso];
        if (uniformData && uniformBytes > 0) {
            if (bindVertexUniform) {
                [enc setVertexBytes:uniformData length:uniformBytes atIndex:0];
            }
            [enc setFragmentBytes:uniformData length:uniformBytes atIndex:0];
        }
        if (extraFragBuf1) [enc setFragmentBuffer:extraFragBuf1 offset:0 atIndex:1];
        if (t0) [enc setFragmentTexture:t0 atIndex:0];
        if (t1) [enc setFragmentTexture:t1 atIndex:1];
        if (t2) [enc setFragmentTexture:t2 atIndex:2];
        if (t3) [enc setFragmentTexture:t3 atIndex:3];
        if (t4) [enc setFragmentTexture:t4 atIndex:4];
        [enc drawPrimitives:primType vertexStart:0 vertexCount:vertCount];
        [enc endEncoding];
    }

    // MetalFX Spatial Scaler (MTL4FXSpatialScaler on Metal 4, MTLFXSpatialScaler on Metal 3)
    id CreateMetalFXSpatialScaler(uint32_t inW, uint32_t inH, uint32_t outW, uint32_t outH,
                                  MTLPixelFormat fmt, bool hdr) {
        if (@available(iOS 16.0, *)) {
            if (![MTLFXSpatialScalerDescriptor supportsDevice:device_]) return nil;
            MTLFXSpatialScalerDescriptor* desc = [MTLFXSpatialScalerDescriptor new];
            desc.inputWidth = inW;
            desc.inputHeight = inH;
            desc.outputWidth = outW;
            desc.outputHeight = outH;
            desc.colorTextureFormat = fmt;
            desc.outputTextureFormat = fmt;
            desc.colorProcessingMode = hdr
                ? MTLFXSpatialScalerColorProcessingModeHDR
                : MTLFXSpatialScalerColorProcessingModePerceptual;

            if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
                if (@available(iOS 26.0, *)) {
                    if (!compiler4_) return nil;
                    id<MTL4FXSpatialScaler> sc4 =
                        [desc newSpatialScalerWithDevice:device_ compiler:(id<MTL4Compiler>)compiler4_];
                    if (sc4) {
                        id<MTLFence> fence = [device_ newFence];
                        if (!fence) return nil;
                        sc4.fence = fence;
                    }
                    return sc4;
                }
#endif
                return nil;
            }
            return [desc newSpatialScalerWithDevice:device_];
        }
        return nil;
    }

    bool EncodeMetalFXSpatial(id scaler, id<MTLTexture> srcTex, id<MTLTexture> dstTex) {
        if (!scaler || !srcTex || !dstTex || !EnsureFrameCommandBuffer()) return false;
        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4FXSpatialScaler> sc4 = (id<MTL4FXSpatialScaler>)scaler;
                sc4.colorTexture = srcTex;
                sc4.outputTexture = dstTex;
                [sc4 encodeToCommandBuffer:(id<MTL4CommandBuffer>)activeCb4_];
                needConsumerBarrier_ = true;
                return true;
            }
#endif
            return false;
        }
        if (@available(iOS 16.0, *)) {
            id<MTLFXSpatialScaler> sc3 = (id<MTLFXSpatialScaler>)scaler;
            sc3.colorTexture = srcTex;
            sc3.outputTexture = dstTex;
            [sc3 encodeToCommandBuffer:activeCb3_];
            return true;
        }
        return false;
    }

    // Thread-safe MetalFX Frame Interpolator builder for background warm-up queues.
    // Uses only the passed device and a local MTL4Compiler on Metal 4 (zero contention with compiler4_).
    static id BuildMetalFXFrameInterpolatorStandalone(id<MTLDevice> dev,
                                                      bool wantMetal4,
                                                      uint32_t mvW, uint32_t mvH,
                                                      uint32_t interpW, uint32_t interpH,
                                                      MTLPixelFormat fmt,
                                                      MTLTextureUsage& outColorUsage,
                                                      MTLTextureUsage& outOutputUsage,
                                                      MTLTextureUsage& outDepthUsage,
                                                      MTLTextureUsage& outMotionUsage,
                                                      id<MTLFence> __strong& outFence) {
        outColorUsage  = MTLTextureUsageShaderRead;
        outOutputUsage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        outDepthUsage  = MTLTextureUsageShaderRead;
        outMotionUsage = MTLTextureUsageShaderRead;
        outFence = nil;
#if BEETLE_HAVE_MTL4_SDK && __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
        if (@available(iOS 26.0, *)) {
            if (!dev) return nil;
            if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm) return nil;
            if (![MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) return nil;
            MTLFXFrameInterpolatorDescriptor* desc = [MTLFXFrameInterpolatorDescriptor new];
            desc.colorTextureFormat  = fmt;
            desc.outputTextureFormat = fmt;
            desc.depthTextureFormat  = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth   = mvW;
            desc.inputHeight  = mvH;
            desc.outputWidth  = interpW;
            desc.outputHeight = interpH;

            if (wantMetal4) {
                if (![MTLFXFrameInterpolatorDescriptor supportsMetal4FX:dev]) {
                    return nil;
                }
                NSError* compErr = nil;
                id<MTL4Compiler> localCompiler =
                    [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&compErr];
                if (!localCompiler) return nil;
                id<MTL4FXFrameInterpolator> fi4 =
                    [desc newFrameInterpolatorWithDevice:dev compiler:localCompiler];
                if (!fi4) return nil;
                id<MTLFence> fence = [dev newFence];
                if (!fence) return nil;
                fi4.fence = fence;
                outFence = fence;
                outColorUsage  = fi4.colorTextureUsage;
                outOutputUsage = fi4.outputTextureUsage;
                outDepthUsage  = fi4.depthTextureUsage;
                outMotionUsage = fi4.motionTextureUsage;
                return fi4;
            }
            id<MTLFXFrameInterpolator> fi3 = [desc newFrameInterpolatorWithDevice:dev];
            if (!fi3) return nil;
            outColorUsage  = fi3.colorTextureUsage;
            outOutputUsage = fi3.outputTextureUsage;
            outDepthUsage  = fi3.depthTextureUsage;
            outMotionUsage = fi3.motionTextureUsage;
            return fi3;
        }
#else
        (void)dev; (void)wantMetal4; (void)mvW; (void)mvH; (void)interpW; (void)interpH; (void)fmt;
#endif
        return nil;
    }

    // MetalFX Frame Interpolator (MTL4FXFrameInterpolator on Metal 4 / MTLFXFrameInterpolator on Metal 3, iOS 26+)
    id CreateMetalFXFrameInterpolator(uint32_t mvW, uint32_t mvH,
                                      uint32_t interpW, uint32_t interpH,
                                      MTLPixelFormat fmt,
                                      MTLTextureUsage& outColorUsage,
                                      MTLTextureUsage& outOutputUsage,
                                      MTLTextureUsage& outDepthUsage,
                                      MTLTextureUsage& outMotionUsage,
                                      id<MTLFence> __strong& outFence) {
        outColorUsage  = MTLTextureUsageShaderRead;
        outOutputUsage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        outDepthUsage  = MTLTextureUsageShaderRead;
        outMotionUsage = MTLTextureUsageShaderRead;
        outFence = nil;
#if BEETLE_HAVE_MTL4_SDK && __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
        if (@available(iOS 26.0, *)) {
            if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm) return nil;
            if (![MTLFXFrameInterpolatorDescriptor supportsDevice:device_]) return nil;
            MTLFXFrameInterpolatorDescriptor* desc = [MTLFXFrameInterpolatorDescriptor new];
            desc.colorTextureFormat  = fmt;
            desc.outputTextureFormat = fmt;
            desc.depthTextureFormat  = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth   = mvW;
            desc.inputHeight  = mvH;
            desc.outputWidth  = interpW;
            desc.outputHeight = interpH;

            if (useMetal4_) {
                if (!compiler4_ || ![MTLFXFrameInterpolatorDescriptor supportsMetal4FX:device_]) {
                    return nil;
                }
                id<MTL4FXFrameInterpolator> fi4 =
                    [desc newFrameInterpolatorWithDevice:device_ compiler:(id<MTL4Compiler>)compiler4_];
                if (!fi4) return nil;
                id<MTLFence> fence = [device_ newFence];
                if (!fence) return nil;
                fi4.fence = fence;
                outFence = fence;
                outColorUsage  = fi4.colorTextureUsage;
                outOutputUsage = fi4.outputTextureUsage;
                outDepthUsage  = fi4.depthTextureUsage;
                outMotionUsage = fi4.motionTextureUsage;
                return fi4;
            }
            id<MTLFXFrameInterpolator> fi3 = [desc newFrameInterpolatorWithDevice:device_];
            if (!fi3) return nil;
            outColorUsage  = fi3.colorTextureUsage;
            outOutputUsage = fi3.outputTextureUsage;
            outDepthUsage  = fi3.depthTextureUsage;
            outMotionUsage = fi3.motionTextureUsage;
            return fi3;
        }
#else
        (void)mvW; (void)mvH; (void)interpW; (void)interpH; (void)fmt;
#endif
        return nil;
    }

    bool EncodeMetalFXFrameInterpolate(id fiObj,
                                       id<MTLTexture> curHalf,
                                       id<MTLTexture> prevHalf,
                                       id<MTLTexture> depthTex,
                                       id<MTLTexture> motionTex,
                                       id<MTLTexture> outMid,
                                       float dtSec,
                                       float aspect,
                                       bool resetHistory) {
        if (!fiObj || !curHalf || !prevHalf || !depthTex || !motionTex || !outMid || !EnsureFrameCommandBuffer()) {
            return false;
        }
#if BEETLE_HAVE_MTL4_SDK && __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
        if (@available(iOS 26.0, *)) {
            if (useMetal4_) {
                id<MTL4FXFrameInterpolator> fi4 = (id<MTL4FXFrameInterpolator>)fiObj;
                fi4.colorTexture = curHalf;
                fi4.prevColorTexture = prevHalf;
                fi4.depthTexture = depthTex;
                fi4.motionTexture = motionTex;
                fi4.outputTexture = outMid;
                fi4.motionVectorScaleX = 1.0f;
                fi4.motionVectorScaleY = 1.0f;
                fi4.deltaTime = dtSec;
                fi4.nearPlane = 0.1f;
                fi4.farPlane = 1000.0f;
                fi4.fieldOfView = 60.0f;
                fi4.aspectRatio = aspect;
                fi4.jitterOffsetX = 0.0f;
                fi4.jitterOffsetY = 0.0f;
                fi4.depthReversed = NO;
                fi4.shouldResetHistory = resetHistory ? YES : NO;
                [fi4 encodeToCommandBuffer:(id<MTL4CommandBuffer>)activeCb4_];
                fi4.colorTexture = nil;
                fi4.prevColorTexture = nil;
                fi4.depthTexture = nil;
                fi4.motionTexture = nil;
                fi4.outputTexture = nil;
                needConsumerBarrier_ = true;
                return true;
            }
            id<MTLFXFrameInterpolator> fi3 = (id<MTLFXFrameInterpolator>)fiObj;
            fi3.colorTexture = curHalf;
            fi3.prevColorTexture = prevHalf;
            fi3.depthTexture = depthTex;
            fi3.motionTexture = motionTex;
            fi3.outputTexture = outMid;
            fi3.motionVectorScaleX = 1.0f;
            fi3.motionVectorScaleY = 1.0f;
            fi3.deltaTime = dtSec;
            fi3.nearPlane = 0.1f;
            fi3.farPlane = 1000.0f;
            fi3.fieldOfView = 60.0f;
            fi3.aspectRatio = aspect;
            fi3.jitterOffsetX = 0.0f;
            fi3.jitterOffsetY = 0.0f;
            fi3.depthReversed = NO;
            fi3.shouldResetHistory = resetHistory ? YES : NO;
            [fi3 encodeToCommandBuffer:activeCb3_];
            fi3.colorTexture = nil;
            fi3.prevColorTexture = nil;
            fi3.depthTexture = nil;
            fi3.motionTexture = nil;
            fi3.outputTexture = nil;
            return true;
        }
#else
        (void)dtSec; (void)aspect; (void)resetHistory;
#endif
        return false;
    }

    // Single-encoder 1/2 color + 1/4 & 1/16 YCoCg pyramid + coarse -> fwd/bwd 8x8 -> 4x4 sub-pixel flow + occlusion map + optional PGXP depth downsample
    void EncodeFiOpticalFlow(id<MTLComputePipelineState> psoLuma,
                             id<MTLComputePipelineState> psoCoarse,
                             id<MTLComputePipelineState> psoFine,
                             id<MTLComputePipelineState> psoRefine4,
                             id<MTLComputePipelineState> psoUpsample,
                             id<MTLTexture> curSrc,
                             id<MTLTexture> curHalf,
                             id<MTLTexture> curLuma4,
                             id<MTLTexture> curLuma16,
                             id<MTLTexture> prevLuma4,
                             id<MTLTexture> prevLuma16,
                             id<MTLTexture> motionTex,
                             id<MTLTexture> confTex,
                             id<MTLBuffer> coarseMvBuf,
                             id<MTLBuffer> fineMvBuf,
                             id<MTLBuffer> bwdMvBuf,
                             id<MTLBuffer> fine4MvBuf,
                             id<MTLBuffer> cutCounterBuf,
                             id<MTLBuffer> sceneCutBuf,
                             uint32_t mvW, uint32_t mvH,
                             uint32_t l16W, uint32_t l16H,
                             uint32_t coarseBx, uint32_t coarseBy,
                             uint32_t fineBx, uint32_t fineBy,
                             uint32_t fine4Bx, uint32_t fine4By,
                             bool doMotion,
                             id<MTLComputePipelineState> psoDepth = nil,
                             id<MTLTexture> srcDepth = nil,
                             id<MTLTexture> dstDepth = nil,
                             const float* depthSrcUvRect = nullptr,
                             const float* depthActiveSubRect = nullptr) {
        if (!psoLuma || !curSrc || !curHalf || !curLuma4 || !curLuma16 || !EnsureFrameCommandBuffer()) return;
        struct FiMatchParamsHost {
            uint32_t cur_w, cur_h;
            uint32_t bx, by;
            uint32_t pred_bx, pred_by;
            uint32_t pred_stride;
            uint32_t flags;
        };
        struct FiUpsampleParamsHost {
            uint32_t mv_w, mv_h;
            uint32_t bx4, by4;
            uint32_t bx8, by8;
            uint32_t pad0, pad1;
        };
        struct FiDepthParamsHost {
            float src_uv_rect[4];
            float active_sub_rect[4];
            float dst_inv_size[2];
            float pad[2];
        };
        const FiMatchParamsHost coarseP  = { l16W, l16H, coarseBx, coarseBy, 0u, 0u, 1u, 0u };
        const FiMatchParamsHost fineP    = { mvW,  mvH,  fineBx,   fineBy,   coarseBx, coarseBy, 4u, 0u };
        const FiMatchParamsHost bwdFineP = { mvW,  mvH,  fineBx,   fineBy,   coarseBx, coarseBy, 4u, 3u };
        const FiMatchParamsHost refine4P = { mvW,  mvH,  fine4Bx,  fine4By,  fineBx,   fineBy,   2u, 0u };
        const FiUpsampleParamsHost upP   = { mvW,  mvH,  fine4Bx,  fine4By,  fineBx,   fineBy,   0u, 0u };
        const bool doDepth = doMotion && psoDepth && srcDepth && dstDepth && depthSrcUvRect && depthActiveSubRect;
        FiDepthParamsHost depthP{};
        if (doDepth) {
            std::memcpy(depthP.src_uv_rect, depthSrcUvRect, sizeof(depthP.src_uv_rect));
            std::memcpy(depthP.active_sub_rect, depthActiveSubRect, sizeof(depthP.active_sub_rect));
            depthP.dst_inv_size[0] = 1.0f / std::max(float(mvW), 1.0f);
            depthP.dst_inv_size[1] = 1.0f / std::max(float(mvH), 1.0f);
        }
        const MTLSize lumaGroups = MTLSizeMake((mvW + 15u) / 16u, (mvH + 15u) / 16u, 1u);

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> ce = [(id<MTL4CommandBuffer>)activeCb4_ computeCommandEncoder];
                if (needConsumerBarrier_) {
                    [ce barrierAfterQueueStages:MTLStageAll
                                   beforeStages:(MTLStageDispatch | MTLStageBlit)
                              visibilityOptions:MTL4VisibilityOptionDevice];
                    needConsumerBarrier_ = false;
                }
                id<MTL4ArgumentTable> ct = (id<MTL4ArgumentTable>)compArgTable_;
                [ce setArgumentTable:ct];

                // Step 1: 1/2 color + 1/4 & 1/16 YCoCg feature pyramid
                [ce setComputePipelineState:psoLuma];
                [ct setTexture:curSrc.gpuResourceID    atIndex:0];
                [ct setTexture:curLuma4.gpuResourceID  atIndex:1];
                [ct setTexture:curLuma16.gpuResourceID atIndex:2];
                [ct setTexture:curHalf.gpuResourceID   atIndex:3];
                [ce dispatchThreadgroups:lumaGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                if (doMotion && psoCoarse && psoFine && psoRefine4 && psoUpsample && prevLuma4 && prevLuma16 &&
                    motionTex && confTex && coarseMvBuf && fineMvBuf && bwdMvBuf && fine4MvBuf &&
                    cutCounterBuf && sceneCutBuf) {
                    const uint64_t coarseAddr  = AllocUniform(&coarseP,  sizeof(coarseP));
                    const uint64_t fineAddr    = AllocUniform(&fineP,    sizeof(fineP));
                    const uint64_t bwdFineAddr = AllocUniform(&bwdFineP, sizeof(bwdFineP));
                    const uint64_t refine4Addr = AllocUniform(&refine4P, sizeof(refine4P));
                    const uint64_t upAddr      = AllocUniform(&upP,      sizeof(upP));
                    const uint64_t depthAddr   = doDepth ? AllocUniform(&depthP, sizeof(depthP)) : 0ull;

                    [ce fillBuffer:cutCounterBuf range:NSMakeRange(0, 16) value:0];
                    [ce barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                              beforeEncoderStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionDevice];

                    // Step 2: Coarse 1/16 YCoCg search (128 threads = 4 SIMD-groups, 2x higher active occupancy)
                    [ce setComputePipelineState:psoCoarse];
                    [ct setTexture:curLuma16.gpuResourceID  atIndex:0];
                    [ct setTexture:prevLuma16.gpuResourceID atIndex:1];
                    [ct setAddress:coarseAddr               atIndex:0];
                    [ct setAddress:coarseMvBuf.gpuAddress   atIndex:1];
                    [ce dispatchThreadgroups:MTLSizeMake(coarseBx, coarseBy, 1)
                       threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                    [ce barrierAfterEncoderStages:MTLStageDispatch
                              beforeEncoderStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionDevice];

                    // Step 3a+3b: Forward (cur->prev) + Backward (prev->cur, flags=3 skips cut_blocks)
                    // fine 8x8 YCoCg refinement run concurrently (disjoint outputs fineMvBuf/cutCounterBuf vs bwdMvBuf)
                    // sharing curLuma4/prevLuma4/coarseMvBuf in Apple GPU SLC/L2.
                    [ce setComputePipelineState:psoFine];
                    [ct setTexture:curLuma4.gpuResourceID   atIndex:0];
                    [ct setTexture:prevLuma4.gpuResourceID  atIndex:1];
                    [ct setAddress:fineAddr                 atIndex:0];
                    [ct setAddress:coarseMvBuf.gpuAddress   atIndex:1];
                    [ct setAddress:fineMvBuf.gpuAddress     atIndex:2];
                    [ct setAddress:cutCounterBuf.gpuAddress atIndex:3];
                    [ce dispatchThreadgroups:MTLSizeMake(fineBx, fineBy, 1)
                       threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                    [ct setTexture:prevLuma4.gpuResourceID  atIndex:0];
                    [ct setTexture:curLuma4.gpuResourceID   atIndex:1];
                    [ct setAddress:bwdFineAddr              atIndex:0];
                    [ct setAddress:coarseMvBuf.gpuAddress   atIndex:1];
                    [ct setAddress:bwdMvBuf.gpuAddress      atIndex:2];
                    [ct setAddress:cutCounterBuf.gpuAddress atIndex:3];
                    [ce dispatchThreadgroups:MTLSizeMake(fineBx, fineBy, 1)
                       threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    [ce barrierAfterEncoderStages:MTLStageDispatch
                              beforeEncoderStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionDevice];

                    // Step 4: Fine 4x4 sub-block YCoCg + 2D parabolic sub-pixel refinement (cur->prev)
                    [ce setComputePipelineState:psoRefine4];
                    [ct setTexture:curLuma4.gpuResourceID   atIndex:0];
                    [ct setTexture:prevLuma4.gpuResourceID  atIndex:1];
                    [ct setAddress:refine4Addr              atIndex:0];
                    [ct setAddress:fineMvBuf.gpuAddress     atIndex:1];
                    [ct setAddress:fine4MvBuf.gpuAddress    atIndex:2];
                    [ce dispatchThreadgroups:MTLSizeMake(fine4Bx, fine4By, 1)
                       threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
                    [ce barrierAfterEncoderStages:MTLStageDispatch
                              beforeEncoderStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionDevice];

                    // Step 5: 3x3 VMF + sub-pixel YCoCg bilateral upsample + forward-backward confidence map
                    [ce setComputePipelineState:psoUpsample];
                    [ct setAddress:fine4MvBuf.gpuAddress    atIndex:0];
                    [ct setAddress:bwdMvBuf.gpuAddress      atIndex:1];
                    [ct setAddress:cutCounterBuf.gpuAddress atIndex:2];
                    [ct setAddress:sceneCutBuf.gpuAddress   atIndex:3];
                    [ct setAddress:upAddr                   atIndex:4];
                    [ct setTexture:motionTex.gpuResourceID  atIndex:0];
                    [ct setTexture:curLuma4.gpuResourceID   atIndex:1];
                    [ct setTexture:prevLuma4.gpuResourceID  atIndex:2];
                    [ct setTexture:confTex.gpuResourceID    atIndex:3];
                    // Step 5+6: Upsample + optional PGXP Depth downsample run concurrently
                    // (disjoint resources: motionTex/confTex/sceneCutBuf vs srcDepth->dstDepth).
                    [ce dispatchThreadgroups:lumaGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                    if (doDepth) {
                        [ce setComputePipelineState:psoDepth];
                        [ct setTexture:srcDepth.gpuResourceID atIndex:0];
                        [ct setTexture:dstDepth.gpuResourceID atIndex:1];
                        [ct setAddress:depthAddr              atIndex:0];
                        [ce dispatchThreadgroups:lumaGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    }
                }

                [ce barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                     beforeQueueStages:(MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
                return;
            }
#endif
            return;
        }

        if (doMotion && cutCounterBuf) {
            id<MTLBlitCommandEncoder> blit = [activeCb3_ blitCommandEncoder];
            [blit fillBuffer:cutCounterBuf range:NSMakeRange(0, 16) value:0];
            [blit endEncoding];
        }
        id<MTLComputeCommandEncoder> ce = [activeCb3_ computeCommandEncoder];
        [ce setComputePipelineState:psoLuma];
        [ce setTexture:curSrc    atIndex:0];
        [ce setTexture:curLuma4  atIndex:1];
        [ce setTexture:curLuma16 atIndex:2];
        [ce setTexture:curHalf   atIndex:3];
        [ce dispatchThreadgroups:lumaGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        if (doMotion && psoCoarse && psoFine && psoRefine4 && psoUpsample && prevLuma4 && prevLuma16 &&
            motionTex && confTex && coarseMvBuf && fineMvBuf && bwdMvBuf && fine4MvBuf &&
            cutCounterBuf && sceneCutBuf) {
            [ce setComputePipelineState:psoCoarse];
            [ce setTexture:curLuma16  atIndex:0];
            [ce setTexture:prevLuma16 atIndex:1];
            [ce setBytes:&coarseP length:sizeof(coarseP) atIndex:0];
            [ce setBuffer:coarseMvBuf offset:0 atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake(coarseBx, coarseBy, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];

            [ce setComputePipelineState:psoFine];
            [ce setTexture:curLuma4  atIndex:0];
            [ce setTexture:prevLuma4 atIndex:1];
            [ce setBytes:&fineP length:sizeof(fineP) atIndex:0];
            [ce setBuffer:coarseMvBuf   offset:0 atIndex:1];
            [ce setBuffer:fineMvBuf     offset:0 atIndex:2];
            [ce setBuffer:cutCounterBuf offset:0 atIndex:3];
            [ce dispatchThreadgroups:MTLSizeMake(fineBx, fineBy, 1)
               threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

            [ce setComputePipelineState:psoFine];
            [ce setTexture:prevLuma4 atIndex:0];
            [ce setTexture:curLuma4  atIndex:1];
            [ce setBytes:&bwdFineP length:sizeof(bwdFineP) atIndex:0];
            [ce setBuffer:coarseMvBuf   offset:0 atIndex:1];
            [ce setBuffer:bwdMvBuf      offset:0 atIndex:2];
            [ce setBuffer:cutCounterBuf offset:0 atIndex:3];
            [ce dispatchThreadgroups:MTLSizeMake(fineBx, fineBy, 1)
               threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

            [ce setComputePipelineState:psoRefine4];
            [ce setTexture:curLuma4  atIndex:0];
            [ce setTexture:prevLuma4 atIndex:1];
            [ce setBytes:&refine4P length:sizeof(refine4P) atIndex:0];
            [ce setBuffer:fineMvBuf  offset:0 atIndex:1];
            [ce setBuffer:fine4MvBuf offset:0 atIndex:2];
            [ce dispatchThreadgroups:MTLSizeMake(fine4Bx, fine4By, 1)
               threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];

            [ce setComputePipelineState:psoUpsample];
            [ce setBuffer:fine4MvBuf    offset:0 atIndex:0];
            [ce setBuffer:bwdMvBuf      offset:0 atIndex:1];
            [ce setBuffer:cutCounterBuf offset:0 atIndex:2];
            [ce setBuffer:sceneCutBuf   offset:0 atIndex:3];
            [ce setBytes:&upP length:sizeof(upP) atIndex:4];
            [ce setTexture:motionTex atIndex:0];
            [ce setTexture:curLuma4  atIndex:1];
            [ce setTexture:prevLuma4 atIndex:2];
            [ce setTexture:confTex   atIndex:3];
            [ce dispatchThreadgroups:lumaGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            if (doDepth) {
                [ce setComputePipelineState:psoDepth];
                [ce setTexture:srcDepth atIndex:0];
                [ce setTexture:dstDepth atIndex:1];
                [ce setBytes:&depthP length:sizeof(depthP) atIndex:0];
                [ce dispatchThreadgroups:lumaGroups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            }
        }
        [ce endEncoding];
    }

    // Thread-safe synchronous copy pass for screenshots / RewindTranslation OCR (may run on UI thread!)
    bool EncodeAndWaitSyncCopy(id<MTLRenderPipelineState> pso,
                               id<MTLTexture> stagingDst,
                               id<MTLTexture> srcTex,
                               const void* uniformData,
                               size_t uniformBytes,
                               bool alreadyTracked = false) {
        if (!pso || !stagingDst || !srcTex || !uniformData || uniformBytes == 0) return false;

        if (useMetal4_) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                std::lock_guard<std::mutex> opLk(syncOpMutex_);
                id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)syncAlloc_;
                id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)syncCb_;
                if (!alloc || !cb || !syncUniformBuf_ || !q4_) return false;
                if (uniformBytes > kSyncUniformBytes) return false;

                if (!alreadyTracked) {
                    TrackAllocation(stagingDst);
                }
                std::memcpy(syncUniformBuf_.contents, uniformData, uniformBytes);
                const uint64_t uAddr = syncUniformBuf_.gpuAddress;

                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];

                MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                rp.colorAttachments[0].texture = stagingDst;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;

                id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc barrierAfterQueueStages:MTLStageAll
                                beforeStages:(MTLStageVertex | MTLStageFragment)
                           visibilityOptions:MTL4VisibilityOptionDevice];
                [enc setRenderPipelineState:pso];

                id<MTL4ArgumentTable> vt = (id<MTL4ArgumentTable>)syncVertArgTable_;
                id<MTL4ArgumentTable> ft = (id<MTL4ArgumentTable>)syncFragArgTable_;
                [vt setAddress:uAddr atIndex:0];
                [ft setAddress:uAddr atIndex:0];
                [ft setTexture:srcTex.gpuResourceID atIndex:0];
                [ft setTexture:srcTex.gpuResourceID atIndex:1];
                [enc setArgumentTable:vt atStages:MTLRenderStageVertex];
                [enc setArgumentTable:ft atStages:MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cb endCommandBuffer];

                dispatch_semaphore_t doneSem = syncOpSem_;
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                    (void)fb;
                    dispatch_semaphore_signal(doneSem);
                }];
                {
                    std::lock_guard<std::mutex> lk(commitMutex_);
                    CommitResidencyIfDirtyLocked();
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [(id<MTL4CommandQueue>)q4_ commit:cbs count:1 options:opts];
                }
                dispatch_semaphore_wait(doneSem, DISPATCH_TIME_FOREVER);

                if (!alreadyTracked) {
                    // Safe to remove temporary staging texture from residency set now that GPU completed
                    RemoveRetiredAllocations(@[ stagingDst ]);
                }
                return true;
            }
#endif
            return false;
        }

        id<MTLCommandQueue> q3 = EnsureQueue3();
        if (!q3) return false;
        id<MTLCommandBuffer> cmd = [q3 commandBuffer];
        if (!cmd) return false;
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = stagingDst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pso];
        [enc setVertexBytes:uniformData length:uniformBytes atIndex:0];
        [enc setFragmentBytes:uniformData length:uniformBytes atIndex:0];
        [enc setFragmentTexture:srcTex atIndex:0];
        [enc setFragmentTexture:srcTex atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return true;
    }

private:
    void EmitErrorLog(const char* msg) {
        auto fn = errorLogFn_.load(std::memory_order_acquire);
        if (fn && msg && msg[0]) {
            fn(msg);
        }
    }

    void NoteMetal4FeedbackError(const char* kind, NSError* err) {
        const uint32_t consec = consecutiveCommitErrors_.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        needResidencyRefresh_.store(true, std::memory_order_release);
        const uint32_t logged = loggedCommitErrors_.fetch_add(1u, std::memory_order_relaxed);
        if (logged < 5u) {
            char buf[384];
            const char* dom = (err && err.domain) ? err.domain.UTF8String : "unknown";
            const char* desc = (err && err.localizedDescription) ? err.localizedDescription.UTF8String : "none";
            std::snprintf(buf, sizeof(buf),
                          "[beetle-metal][mtl4-err] kind=%s consec=%u domain=%s code=%ld desc=%s",
                          kind ? kind : "commit", consec, dom, (long)(err ? err.code : 0), desc);
            EmitErrorLog(buf);
        }
    }

    void RecoverFromPersistentMetal4Fault() {
        if (!useMetal4_) return;
        WaitIdleSync();
        id<MTLCommandQueue> q3 = EnsureQueue3();
        if (!q3) {
            consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
            return;
        }
        useMetal4_ = false;
        activeCb4_ = nil;
        frameCmdOpen_ = false;
        frameCbPhase_ = FrameCbPhase::Offscreen;
        frameHadAsyncCommit_ = false;
        slotFlightActive_ = false;
        needConsumerBarrier_ = false;
        nextSlotNeedsConsumerBarrier_ = false;
        consecutiveCommitErrors_.store(0u, std::memory_order_relaxed);
        EmitErrorLog("[beetle-metal][mtl4-recovery] switched to metal3 fallback after repeated MTL4CommitFeedback errors");
    }

    void ReleaseSlotFlightRef(uint32_t s) {
        if (s >= kRuntimeInFlight) return;
        if (slotFlight_[s].pending.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
            FinalizeSlotFlight(s);
        }
    }

    void FinalizeSlotFlight(uint32_t s) {
        auto& st = slotFlight_[s];
        dispatch_semaphore_t sem = nil;
        bool releaseSem = false;
        bool hadError = false;
        bool hadGpuWork = false;
        bool hasOff = false;
        bool hasPres = false;
        double midGpuMs = 0.0;
        double offMs = 0.0;
        double presMs = 0.0;
        double offStart = 0.0, offEnd = 0.0;
        double presStart = 0.0, presEnd = 0.0;
        std::atomic<double>* lastGpuMsOut = nullptr;
        std::atomic<double>* extraGpuMsOut = nullptr;
        bool hasTsSnap = false;
        GpuPassCommitSnapshot tsSnap{};
        id capturedTsHeap = nil;
        uint64_t capturedTsFreq = 0;

        {
            std::lock_guard<std::mutex> lk(st.cbMutex);
            sem = st.sem;
            st.sem = nil;
            releaseSem = st.releaseSem;
            st.releaseSem = false;
            hadError = st.hadError;
            hadGpuWork = st.hadGpuWork;
            hasOff = st.hasOffTiming;
            hasPres = st.hasPresTiming;
            midGpuMs = st.midGpuMs;
            offMs = st.offscreenGpuMs;
            presMs = st.presentGpuMs;
            offStart = st.offStartSec;
            offEnd = st.offEndSec;
            presStart = st.presStartSec;
            presEnd = st.presEndSec;
            lastGpuMsOut = st.lastGpuMsOut;
            st.lastGpuMsOut = nullptr;
            extraGpuMsOut = st.extraGpuMsOut;
            st.extraGpuMsOut = nullptr;
            hasTsSnap = st.hasTsSnap;
            if (hasTsSnap) {
                tsSnap = st.tsSnap;
                st.hasTsSnap = false;
            }
            capturedTsHeap = st.tsHeap;
            st.tsHeap = nil;
            capturedTsFreq = st.tsFreq;
        }

        if (!hadError && hadGpuWork) {
            double marginalPresMs = presMs;
            double dwGapMs = 0.0;
            if (hasOff && hasPres) {
                if (presEnd <= offEnd) {
                    marginalPresMs = 0.0;
                } else if (presStart < offEnd) {
                    marginalPresMs = std::min(presMs, (presEnd - offEnd) * 1000.0);
                }
                if (presStart > offEnd) {
                    dwGapMs = (presStart - offEnd) * 1000.0;
                }
            }
            const double totalGpu = offMs + marginalPresMs + midGpuMs;
            if (totalGpu > 0.0 && lastGpuMsOut) {
                lastGpuMsOut->store(totalGpu, std::memory_order_relaxed);
            }

            double stageMs[(size_t)GpuPassStage::Count] = {};
            double spanWallMs = 0.0;
            bool hadAny = false;
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                if (hasTsSnap && capturedTsHeap && capturedTsFreq > 0) {
                    std::memcpy(stageMs, tsSnap.syncStageMs, sizeof(stageMs));
                    for (size_t stIdx = 0; stIdx < (size_t)GpuPassStage::Count; ++stIdx) {
                        if (stageMs[stIdx] > 0.0) hadAny = true;
                    }
                    if (tsSnap.tsUsed > 0 && tsSnap.spanCount > 0) {
                        @autoreleasepool {
                            NSData* data = [(id<MTL4CounterHeap>)capturedTsHeap
                                resolveCounterRange:NSMakeRange(0, tsSnap.tsUsed)];
                            if (data && data.length >= size_t(tsSnap.tsUsed) * sizeof(MTL4TimestampHeapEntry)) {
                                const auto* entries =
                                    reinterpret_cast<const MTL4TimestampHeapEntry*>(data.bytes);
                                const double ticksToMs = 1000.0 / double(capturedTsFreq);
                                uint64_t offMinTs = UINT64_MAX, offMaxTs = 0;
                                uint64_t allMinTs = UINT64_MAX, allMaxTs = 0;
                                for (uint32_t i = 0; i < tsSnap.spanCount; ++i) {
                                    const auto& sp = tsSnap.spans[i];
                                    if (sp.startIdx < tsSnap.tsUsed && sp.endIdx < tsSnap.tsUsed &&
                                        sp.stage < (uint8_t)GpuPassStage::Count) {
                                        const uint64_t t0 = entries[sp.startIdx].timestamp;
                                        const uint64_t t1 = entries[sp.endIdx].timestamp;
                                        if (t0 != 0 && t1 > t0) {
                                            stageMs[sp.stage] += double(t1 - t0) * ticksToMs;
                                            hadAny = true;
                                            if (t0 < allMinTs) allMinTs = t0;
                                            if (t1 > allMaxTs) allMaxTs = t1;
                                            if (sp.stage != (uint8_t)GpuPassStage::Present) {
                                                if (t0 < offMinTs) offMinTs = t0;
                                                if (t1 > offMaxTs) offMaxTs = t1;
                                            }
                                        }
                                    }
                                }
                                if (offMinTs < offMaxTs) {
                                    spanWallMs = double(offMaxTs - offMinTs) * ticksToMs;
                                } else if (allMinTs < allMaxTs) {
                                    spanWallMs = double(allMaxTs - allMinTs) * ticksToMs;
                                }
                            }
                        }
                    }
                }
            }
#else
            (void)capturedTsHeap;
            (void)capturedTsFreq;
#endif
            // Feed true CounterHeap GPU execution span (offscreen wall + present stage, without
            // WindowServer preemption gaps in MTL4CommitFeedback) to the FI budget accumulator.
            if (extraGpuMsOut) {
                double activeWorkMs = totalGpu;
                if (hadAny) {
                    const double stageWall = spanWallMs + stageMs[(size_t)GpuPassStage::Present];
                    if (stageWall > 0.0) {
                        activeWorkMs = (totalGpu > 0.0) ? std::min(totalGpu, stageWall) : stageWall;
                    }
                }
                if (activeWorkMs > 0.0) {
                    extraGpuMsOut->store(activeWorkMs, std::memory_order_relaxed);
                }
            }
            if (hadAny || totalGpu > 0.0) {
                RecordGpuPassSample(totalGpu, offMs, presMs, dwGapMs, spanWallMs,
                                    stageMs, hasTsSnap ? tsSnap.overflowed : false);
            }
        }

        if (releaseSem && sem) {
            dispatch_semaphore_signal(sem);
        }
    }

    id<MTLCommandQueue> EnsureQueue3() {
        std::lock_guard<std::mutex> lk(queue3Mutex_);
        if (!queue3_ && device_) {
            queue3_ = [device_ newCommandQueue];
        }
        return queue3_;
    }

#if BEETLE_HAVE_MTL4_SDK
    API_AVAILABLE(ios(26.0))
    bool InitMetal4Locked(id<MTLDevice> dev) {
        NSError* err = nil;

        dispatch_queue_attr_t qAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        feedbackQueue_ = dispatch_queue_create("com.rewindbox.beetlemetal.m4fb", qAttr);

        MTL4CommandQueueDescriptor* q4d = [MTL4CommandQueueDescriptor new];
        q4d.feedbackQueue = feedbackQueue_;
        id<MTL4CommandQueue> q = [dev newMTL4CommandQueueWithDescriptor:q4d error:&err];
        if (!q) return false;
        q4_ = q;

        presentFeedbackQueue_ = dispatch_queue_create("com.rewindbox.beetlemetal.m4presfb", qAttr);
        MTL4CommandQueueDescriptor* pq4d = [MTL4CommandQueueDescriptor new];
        pq4d.feedbackQueue = presentFeedbackQueue_;
        id<MTL4CommandQueue> pq = [dev newMTL4CommandQueueWithDescriptor:pq4d error:&err];
        presentQ4_ = pq;

        MTLResidencySetDescriptor* rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 256;
        id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:rd error:&err];
        if (!rs) return false;
        resSet_ = rs;
        [q addResidencySet:rs];
        if (pq) [pq addResidencySet:rs];

        compiler4_ = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        if (!compiler4_) return false;

        auto makeAlloc = [&]() -> id<MTL4CommandAllocator> {
            MTL4CommandAllocatorDescriptor* ad = [MTL4CommandAllocatorDescriptor new];
            NSError* ae = nil;
            return [dev newCommandAllocatorWithDescriptor:ad error:&ae];
        };

        for (uint32_t i = 0; i < kRuntimeInFlight; ++i) {
            slotAlloc_[i] = makeAlloc();
            slotContAlloc_[i] = makeAlloc();
            presentMidAlloc_[i] = makeAlloc();
            presentAlloc_[i] = makeAlloc();
            slotCb_[i] = [dev newCommandBuffer];
            slotContCb_[i] = [dev newCommandBuffer];
            presentMidCb_[i] = [dev newCommandBuffer];
            presentCb_[i] = [dev newCommandBuffer];
            uniformRing_[i] = [dev newBufferWithLength:kUniformRingBytes options:MTLResourceStorageModeShared];
            if (!slotAlloc_[i] || !slotContAlloc_[i] || !presentMidAlloc_[i] || !presentAlloc_[i] ||
                !slotCb_[i] || !slotContCb_[i] || !presentMidCb_[i] || !presentCb_[i] || !uniformRing_[i]) {
                return false;
            }
            [rs addAllocation:uniformRing_[i]];
        }

        syncAlloc_ = makeAlloc();
        syncCb_ = [dev newCommandBuffer];
        syncUniformBuf_ = [dev newBufferWithLength:kSyncUniformBytes options:MTLResourceStorageModeShared];
        if (!syncAlloc_ || !syncCb_ || !syncUniformBuf_) return false;
        [rs addAllocation:syncUniformBuf_];

        auto makeTable = [&](NSUInteger nBuf, NSUInteger nTex, NSUInteger nSamp) -> id<MTL4ArgumentTable> {
            MTL4ArgumentTableDescriptor* atd = [MTL4ArgumentTableDescriptor new];
            atd.maxBufferBindCount = nBuf;
            atd.maxTextureBindCount = nTex;
            atd.maxSamplerStateBindCount = nSamp;
            atd.initializeBindings = YES;
            NSError* te = nil;
            return [dev newArgumentTableWithDescriptor:atd error:&te];
        };

        vertArgTable_     = makeTable(4, 0, 0);
        fragArgTable_     = makeTable(4, 6, 2);
        compArgTable_     = makeTable(6, 6, 0);
        syncVertArgTable_ = makeTable(4, 0, 0);
        syncFragArgTable_ = makeTable(4, 6, 2);
        if (!vertArgTable_ || !fragArgTable_ || !compArgTable_ || !syncVertArgTable_ || !syncFragArgTable_) {
            return false;
        }

        syncSem_ = dispatch_semaphore_create(0);
        syncOpSem_ = dispatch_semaphore_create(0);
        bridgeEvent_ = [dev newSharedEvent];

        // Dedicated async ProMotion 120 Hz PresentThread resources (isolated from EmuThread)
        fiReadyEvent_ = [dev newSharedEvent];
        fiReadyEventVal_.store(0u, std::memory_order_relaxed);
        lastWaitedFiReadyVal_ = 0u;
        asyncPresSlotCursor_ = 0u;
        asyncPresentHasInFlight_.store(false, std::memory_order_relaxed);
        asyncPresInFlight_.store(0u, std::memory_order_relaxed);
        asyncPresGpuEmaUs_.store(0ull, std::memory_order_relaxed);
        bool asyncPresOk = (presentQ4_ != nil && fiReadyEvent_ != nil);
        if (asyncPresOk) {
            asyncPresVertArgTable_ = makeTable(4, 0, 0);
            asyncPresFragArgTable_ = makeTable(4, 6, 2);
            asyncPresIdleAlloc_ = makeAlloc();
            asyncPresIdleCb_ = [dev newCommandBuffer];
            asyncPresIdleSem_ = dispatch_semaphore_create(0);
            if (!asyncPresVertArgTable_ || !asyncPresFragArgTable_ ||
                !asyncPresIdleAlloc_ || !asyncPresIdleCb_ || !asyncPresIdleSem_) {
                asyncPresOk = false;
            }
            for (uint32_t i = 0; i < kRuntimeInFlight && asyncPresOk; ++i) {
                asyncPresAlloc_[i] = makeAlloc();
                asyncPresCb_[i] = [dev newCommandBuffer];
                asyncPresUniformBuf_[i] = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
                asyncPresSem_[i] = dispatch_semaphore_create(1);
                if (!asyncPresAlloc_[i] || !asyncPresCb_[i] || !asyncPresUniformBuf_[i] ||
                    !asyncPresSem_[i]) {
                    asyncPresOk = false;
                } else {
                    [rs addAllocation:asyncPresUniformBuf_[i]];
                }
            }
            for (uint32_t i = 0; i < kMaxFiSnapSlots && asyncPresOk; ++i) {
                fiConsumedEvent_[i] = [dev newSharedEvent];
                fiConsumedEventVal_[i].store(0u, std::memory_order_relaxed);
                if (!fiConsumedEvent_[i]) {
                    asyncPresOk = false;
                }
            }
        }
        if (!asyncPresOk) {
            presentQ4_ = nil;
            fiReadyEvent_ = nil;
        }

        // Optional per-slot hardware GPU timestamp counter heaps (isolated per in-flight slot so
        // EmuThread BeginSlot invalidateCounterRange never races feedbackQueue_ resolveCounterRange).
        for (uint32_t i = 0; i < kRuntimeInFlight; ++i) {
            tsHeap_[i] = nil;
        }
        timestampFreq_ = 0;
        if ([dev respondsToSelector:@selector(queryTimestampFrequency)]) {
            const uint64_t freq = [dev queryTimestampFrequency];
            if (freq > 0) {
                MTL4CounterHeapDescriptor* chd = [MTL4CounterHeapDescriptor new];
                chd.type = MTL4CounterHeapTypeTimestamp;
                chd.count = kMaxTsEntriesPerSlot;
                bool allHeapsOk = true;
                for (uint32_t i = 0; i < kRuntimeInFlight; ++i) {
                    NSError* che = nil;
                    id<MTL4CounterHeap> heap = [dev newCounterHeapWithDescriptor:chd error:&che];
                    if (!heap) {
                        allHeapsOk = false;
                        break;
                    }
                    tsHeap_[i] = heap;
                }
                if (allHeapsOk) {
                    timestampFreq_ = freq;
                    for (uint32_t i = 0; i < kRuntimeInFlight; ++i) {
                        id heap = tsHeap_[i];
                        if ([heap conformsToProtocol:@protocol(MTLAllocation)]) {
                            [rs addAllocation:(id<MTLAllocation>)heap];
                        }
                    }
                } else {
                    for (uint32_t i = 0; i < kRuntimeInFlight; ++i) {
                        tsHeap_[i] = nil;
                    }
                }
            }
        }

        [rs commit];
        resDirty_ = false;
        return true;
    }

#if BEETLE_HAVE_MTL4_SDK
    // Must be called while holding commitMutex_. Emits a GPU-to-GPU wait on q4_ ONLY if
    // presentQ4_ actually has unfinished reads of FI snapshot `waitSnap`.
    API_AVAILABLE(ios(26.0))
    void EmitMainWaitFiSnapConsumedLocked(id<MTL4CommandQueue> q, int waitSnap, uint64_t waitVal) {
        if (!q || waitSnap < 0 || waitSnap >= int(kMaxFiSnapSlots) || !fiConsumedEvent_[waitSnap]) {
            return;
        }
        const uint64_t latestQueued = fiConsumedEventVal_[waitSnap].load(std::memory_order_acquire);
        const uint64_t needVal = std::max(waitVal, latestQueued);
        if (needVal > 0 && fiConsumedEvent_[waitSnap].signaledValue < needVal) {
            [q waitForEvent:fiConsumedEvent_[waitSnap] value:needVal];
        }
    }
#endif

    void CleanupMetal4Partial() {
        q4_ = nil;
        presentQ4_ = nil;
        compiler4_ = nil;
        resSet_ = nil;
        timestampFreq_ = 0;
        for (uint32_t i = 0; i < kRuntimeInFlight; ++i) {
            tsHeap_[i] = nil;
            slotAlloc_[i] = nil;
            slotContAlloc_[i] = nil;
            presentMidAlloc_[i] = nil;
            presentAlloc_[i] = nil;
            slotCb_[i] = nil;
            slotContCb_[i] = nil;
            presentMidCb_[i] = nil;
            presentCb_[i] = nil;
            uniformRing_[i] = nil;
            asyncPresAlloc_[i] = nil;
            asyncPresCb_[i] = nil;
            asyncPresUniformBuf_[i] = nil;
            asyncPresSem_[i] = nil;
        }
        for (uint32_t i = 0; i < kMaxFiSnapSlots; ++i) {
            fiConsumedEvent_[i] = nil;
        }
        syncAlloc_ = nil;
        syncCb_ = nil;
        syncUniformBuf_ = nil;
        vertArgTable_ = nil;
        fragArgTable_ = nil;
        compArgTable_ = nil;
        syncVertArgTable_ = nil;
        syncFragArgTable_ = nil;
        asyncPresVertArgTable_ = nil;
        asyncPresFragArgTable_ = nil;
        asyncPresIdleAlloc_ = nil;
        asyncPresIdleCb_ = nil;
        asyncPresIdleSem_ = nil;
        bridgeEvent_ = nil;
        fiReadyEvent_ = nil;
        lastWaitedFiReadyVal_ = 0;
        asyncPresentHasInFlight_.store(false, std::memory_order_relaxed);
        asyncPresInFlight_.store(0u, std::memory_order_relaxed);
        asyncPresGpuEmaUs_.store(0ull, std::memory_order_relaxed);
    }

    API_AVAILABLE(ios(26.0))
    void ResolveSlotTimestampsIntoSyncAccumLocked(uint32_t s, bool valid) {
        if (s >= kRuntimeInFlight || !tsHeap_[s] || timestampFreq_ == 0) {
            if (s < kRuntimeInFlight) {
                slotTsCursor_[s] = 0;
                slotSpanCount_[s] = 0;
            }
            activeGpuSpanOpen_ = false;
            return;
        }
        const uint32_t used = slotTsCursor_[s];
        const uint32_t nSpans = slotSpanCount_[s];
        if (used > 0) {
            id<MTL4CounterHeap> heap = (id<MTL4CounterHeap>)tsHeap_[s];
            if (valid && nSpans > 0) {
                @autoreleasepool {
                    NSData* data = [heap resolveCounterRange:NSMakeRange(0, used)];
                    if (data && data.length >= size_t(used) * sizeof(MTL4TimestampHeapEntry)) {
                        const auto* entries = reinterpret_cast<const MTL4TimestampHeapEntry*>(data.bytes);
                        const double ticksToMs = 1000.0 / double(timestampFreq_);
                        for (uint32_t i = 0; i < nSpans; ++i) {
                            const auto& sp = slotSpans_[s][i];
                            if (sp.startIdx < used && sp.endIdx < used && sp.stage < (uint8_t)GpuPassStage::Count) {
                                const uint64_t t0 = entries[sp.startIdx].timestamp;
                                const uint64_t t1 = entries[sp.endIdx].timestamp;
                                if (t0 != 0 && t1 > t0) {
                                    slotSyncStageMs_[s][sp.stage] += double(t1 - t0) * ticksToMs;
                                }
                            }
                        }
                    }
                }
            }
            [heap invalidateCounterRange:NSMakeRange(0, used)];
        }
        slotTsCursor_[s] = 0;
        slotSpanCount_[s] = 0;
        activeGpuSpanOpen_ = false;
    }
#endif

    void RecordGpuPassSample(double totalGpuMs,
                             double offscreenGpuMs,
                             double presentCbGpuMs,
                             double drawableWaitGapMs,
                             double spanWallMs,
                             const double stageMs[(size_t)GpuPassStage::Count],
                             bool overflowed) {
        std::lock_guard<std::mutex> lk(gpuPassMutex_);
        gpuPassWin_.sampleCount++;
        if (overflowed) gpuPassWin_.overflowFrames++;
        gpuPassWin_.totalGpuMs += totalGpuMs;
        gpuPassWin_.offscreenGpuMs += offscreenGpuMs;
        gpuPassWin_.presentCbGpuMs += presentCbGpuMs;
        gpuPassWin_.drawableWaitGapMs += drawableWaitGapMs;
        gpuPassWin_.spanWallMs += spanWallMs;
        for (size_t i = 0; i < (size_t)GpuPassStage::Count; ++i) {
            gpuPassWin_.stageMs[i] += stageMs[i];
        }
    }

    void CommitResidencyIfDirtyLocked() {
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lk(resMutex_);
            if (resDirty_ && resSet_) {
                [(id<MTLResidencySet>)resSet_ commit];
                resDirty_ = false;
            }
        }
#endif
    }

    NSArray* TakePendingRetireBatch() {
        std::lock_guard<std::mutex> lk(resMutex_);
        if (!pendingRetire_ || pendingRetire_.count == 0) return @[];
        NSArray* batch = [pendingRetire_ copy];
        [pendingRetire_ removeAllObjects];
        return batch;
    }

    void RemoveRetiredAllocations(NSArray* batch) {
        if (!useMetal4_ || !batch || batch.count == 0 || !resSet_) return;
#if BEETLE_HAVE_MTL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lk(resMutex_);
            id<MTLResidencySet> rs = (id<MTLResidencySet>)resSet_;
            for (id obj in batch) {
                if ([obj conformsToProtocol:@protocol(MTLAllocation)]) {
                    [rs removeAllocation:(id<MTLAllocation>)obj];
                    resDirty_ = true;
                }
            }
        }
#endif
    }

    id<MTLDevice> device_ = nil;
    bool useMetal4_ = false;

    std::mutex queue3Mutex_;
    id<MTLCommandQueue> queue3_ = nil;

    // Metal 4 handles (typed as id to keep minimum_ios=18.0 builds warning-free)
    id q4_ = nil;
    id presentQ4_ = nil;
    id compiler4_ = nil;
    id resSet_ = nil;
    id slotAlloc_[kRuntimeInFlight] = {nil, nil, nil};
    id slotContAlloc_[kRuntimeInFlight] = {nil, nil, nil};
    id presentMidAlloc_[kRuntimeInFlight] = {nil, nil, nil};
    id presentAlloc_[kRuntimeInFlight] = {nil, nil, nil};
    id slotCb_[kRuntimeInFlight] = {nil, nil, nil};
    id slotContCb_[kRuntimeInFlight] = {nil, nil, nil};
    id presentMidCb_[kRuntimeInFlight] = {nil, nil, nil};
    id presentCb_[kRuntimeInFlight] = {nil, nil, nil};
    id asyncPresAlloc_[kRuntimeInFlight] = {nil, nil, nil};
    id asyncPresCb_[kRuntimeInFlight] = {nil, nil, nil};
    id<MTLBuffer> asyncPresUniformBuf_[kRuntimeInFlight] = {nil, nil, nil};
    dispatch_semaphore_t asyncPresSem_[kRuntimeInFlight] = {nil, nil, nil};
    id asyncPresVertArgTable_ = nil;
    id asyncPresFragArgTable_ = nil;
    id asyncPresIdleAlloc_ = nil;
    id asyncPresIdleCb_ = nil;
    dispatch_semaphore_t asyncPresIdleSem_ = nil;
    id syncAlloc_ = nil;
    id syncCb_ = nil;
    id vertArgTable_ = nil;
    id fragArgTable_ = nil;
    id compArgTable_ = nil;
    id syncVertArgTable_ = nil;
    id syncFragArgTable_ = nil;

    id<MTLBuffer> uniformRing_[kRuntimeInFlight] = {nil, nil, nil};
    uint32_t uniformCursor_ = 0;
    id<MTLBuffer> syncUniformBuf_ = nil;

    dispatch_queue_t feedbackQueue_ = nil;
    dispatch_queue_t presentFeedbackQueue_ = nil;
    dispatch_semaphore_t syncSem_ = nil;
    dispatch_semaphore_t syncOpSem_ = nil;
    id<MTLSharedEvent> bridgeEvent_ = nil;
    std::atomic<uint64_t> bridgeEventVal_{0};
    id<MTLSharedEvent> fiReadyEvent_ = nil;
    std::atomic<uint64_t> fiReadyEventVal_{0};
    id<MTLSharedEvent> fiConsumedEvent_[kMaxFiSnapSlots] = {};
    std::atomic<uint64_t> fiConsumedEventVal_[kMaxFiSnapSlots];
    uint64_t lastWaitedFiReadyVal_ = 0;
    uint32_t asyncPresSlotCursor_ = 0;
    static constexpr uint32_t kMaxPendingMainWaits = 2u;
    int pendingMainWaitSnapIdx_[kMaxPendingMainWaits] = { -1, -1 };
    uint64_t pendingMainWaitConsumedVal_[kMaxPendingMainWaits] = { 0, 0 };
    uint32_t pendingMainWaitCount_ = 0;
    std::atomic<bool> asyncPresentHasInFlight_{false};
    std::atomic<uint32_t> asyncPresInFlight_{0};
    std::atomic<uint64_t> asyncPresGpuEmaUs_{0};
    std::atomic<uint64_t> asyncPresGpuNsAccum_{0};
    std::atomic<uint32_t> asyncPresGpuCountAccum_{0};

    std::mutex resMutex_;
    bool resDirty_ = false;
    NSMutableArray* pendingRetire_ = nil;

    std::mutex commitMutex_;
    std::mutex syncOpMutex_;
    std::mutex asyncIdleMutex_;
    std::atomic<void (*)(const char*)> errorLogFn_{nullptr};
    std::atomic<uint32_t> consecutiveCommitErrors_{0};
    std::atomic<uint32_t> loggedCommitErrors_{0};
    std::atomic<bool> needResidencyRefresh_{false};

    struct GpuPassSpan {
        uint8_t stage = 0;
        uint16_t startIdx = 0;
        uint16_t endIdx = 0;
    };

    struct GpuPassCommitSnapshot {
        uint32_t slotIndex = 0;
        uint32_t tsUsed = 0;
        uint32_t spanCount = 0;
        bool overflowed = false;
        GpuPassSpan spans[kMaxGpuSpansPerSlot];
        double syncStageMs[(size_t)GpuPassStage::Count];
    };

    struct SlotFlightState {
        std::atomic<uint32_t> pending{0};
        std::mutex cbMutex;
        dispatch_semaphore_t sem = nil;
        bool releaseSem = false;
        std::atomic<double>* lastGpuMsOut = nullptr;
        std::atomic<double>* extraGpuMsOut = nullptr;
        double midGpuMs = 0.0;
        double offscreenGpuMs = 0.0;
        double presentGpuMs = 0.0;
        double offStartSec = 0.0;
        double offEndSec = 0.0;
        double presStartSec = 0.0;
        double presEndSec = 0.0;
        bool hasOffTiming = false;
        bool hasPresTiming = false;
        bool hadError = false;
        bool hadGpuWork = false;
        bool hasTsSnap = false;
        GpuPassCommitSnapshot tsSnap{};
        id tsHeap = nil;
        uint64_t tsFreq = 0;
    };
    SlotFlightState slotFlight_[kRuntimeInFlight];

    enum class FrameCbPhase : uint8_t {
        Offscreen     = 0,
        OffscreenCont = 1,
        PresentMid    = 2,
        PresentFinal  = 3,
    };

    // Active frame recording state (emulation thread only)
    uint32_t activeSlot_ = 0;
    bool frameCmdOpen_ = false;
    FrameCbPhase frameCbPhase_ = FrameCbPhase::Offscreen;
    bool frameHadAsyncCommit_ = false;
    bool m3MidCommitted_ = false;
    std::atomic<double> m3MidGpuMs_{0.0};
    bool slotFlightActive_ = false;
    bool needConsumerBarrier_ = false;
    bool nextSlotNeedsConsumerBarrier_ = false;
    id activeCb4_ = nil;
    id<MTLCommandBuffer> activeCb3_ = nil;
    id<CAMetalDrawable> pendingDrawables_[kMaxPendingDrawables] = {};
    double pendingDrawableTimes_[kMaxPendingDrawables] = {};
    double pendingDrawableMinDurations_[kMaxPendingDrawables] = {};
    uint32_t pendingDrawableCount_ = 0;

    // Metal 4 GPU timestamp heaps (1 per in-flight slot) & per-subpass window accumulators
    id tsHeap_[kRuntimeInFlight] = {nil, nil, nil};
    uint64_t timestampFreq_ = 0;
    uint32_t slotTsCursor_[kRuntimeInFlight] = {};
    uint32_t slotSpanCount_[kRuntimeInFlight] = {};
    bool slotSpanOverflow_[kRuntimeInFlight] = {};
    GpuPassSpan slotSpans_[kRuntimeInFlight][kMaxGpuSpansPerSlot] = {};
    double slotSyncStageMs_[kRuntimeInFlight][(size_t)GpuPassStage::Count] = {};
    bool activeGpuSpanOpen_ = false;
    uint8_t activeGpuSpanStage_ = 0;
    std::mutex gpuPassMutex_;
    GpuPassWindowSnapshot gpuPassWin_{};
};

class ScopedGpuPass {
public:
    ScopedGpuPass(MetalRuntime* rt, GpuPassStage stage)
        : rt_(rt), token_(rt ? rt->BeginGpuPass(stage) : -1) {}
    ~ScopedGpuPass() {
        if (rt_ && token_ >= 0) {
            rt_->EndGpuPass(token_);
        }
    }
    ScopedGpuPass(const ScopedGpuPass&) = delete;
    ScopedGpuPass& operator=(const ScopedGpuPass&) = delete;
private:
    MetalRuntime* rt_ = nullptr;
    int token_ = -1;
};

} // namespace BeetleMetal

#endif // BEETLE_METAL_MTL4_CONTEXT_H
