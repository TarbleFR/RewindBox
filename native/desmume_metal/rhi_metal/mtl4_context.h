// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Runtime for DesmumeMetalCore (iOS 26+ MTLGPUFamilyMetal4),
// with automatic, zero-overhead Metal 3 fallback on iOS 18..25 or non-Metal-4 devices.
//
// Architecture:
//   - Compiles cleanly on Xcode 26.x iPhoneOS SDK (`metal4` APIs gated behind
//     `#if __has_include(<Metal/MTL4CommandQueue.h>)` + `@available(iOS 26.0, *)`).
//   - 3-frame triple-buffered command slots with per-slot MTL4CommandAllocator,
//     reusable MTL4CommandBuffer, reusable MTL4ArgumentTable, bump-allocated
//     uniform ring (MTLStorageModeShared), and MTLSharedEvent timeline pacing.
//   - Persistent MTLResidencySet tracking all long-lived textures/buffers/heaps,
//     plus per-layer drawable residency attachment and deferred safe retirement.
//   - MTL4Compiler + MTLBinaryArchive pipeline state creation with Metal 3 fallback.
//   - Hardware MetalFX Spatial (`MTL4FXSpatialScaler` / `MTLFXSpatialScaler`) and
//     MetalFX Frame Interpolation (`MTL4FXFrameInterpolator` / `MTLFXFrameInterpolator`)
//     runtime probing.

#ifndef DESMUME_METAL_MTL4_CONTEXT_H
#define DESMUME_METAL_MTL4_CONTEXT_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#if __has_include(<Metal/MTL4CommandQueue.h>)
#import <Metal/MTL4CommandQueue.h>
#import <Metal/MTL4CommandBuffer.h>
#import <Metal/MTL4CommandAllocator.h>
#import <Metal/MTL4ArgumentTable.h>
#import <Metal/MTL4Compiler.h>
#import <Metal/MTL4RenderCommandEncoder.h>
#import <Metal/MTL4ComputeCommandEncoder.h>
#import <Metal/MTL4RenderPass.h>
#import <Metal/MTL4CommitFeedback.h>
#define DM_HAS_METAL4_SDK 1
#else
#define DM_HAS_METAL4_SDK 0
#endif

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define DM_HAS_METALFX_SDK 1
#else
#define DM_HAS_METALFX_SDK 0
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace DesmumeMetal {

static constexpr uint32_t kFrameSlots = 4;
static constexpr uint32_t kFiSnapSlots = 4;
static constexpr uint32_t k3DSlots = 2;
static constexpr size_t kUniformRingSlotBytes = 256u * 1024u; // 256 KiB per frame slot (1 MiB total)

// Temporary targeted Seg 44 GPU/clock attribution (to be reverted after measuring next physical IPA)
enum class Gpu3DPassStage : uint8_t {
    TexXbrz = 0,
    SunShadow = 1,
    Geom = 2,
    EdgeFog = 3,
    ShadowMxao = 4,
    PostEnhance = 5,
    SuperRes = 6,
    Count = 7,
};

enum class GpuPresPassStage : uint8_t {
    PreSpatial = 0,
    Vec2DPlan = 1,
    Compose = 2,
    Flow = 3,
    MetalFxFi = 4,
    Count = 5,
};

struct RuntimeDiagSnapshot {
    uint64_t gpu3dSumNs = 0;
    uint64_t gpu3dCount = 0;
    uint64_t gpu3dMaxNs = 0;
    uint64_t q4SumNs = 0;
    uint64_t q4Count = 0;
    uint64_t q4MaxNs = 0;
    uint64_t overlapSumNs = 0;
    uint64_t overlapCount = 0;
    uint64_t stage3DNs[size_t(Gpu3DPassStage::Count)] = {};
    uint64_t ts3DFrames = 0;
    uint64_t stagePresNs[size_t(GpuPresPassStage::Count)] = {};
    uint64_t tsPresFrames = 0;
    bool tsAvailable = false;
};

struct UniformSlice {
    id<MTLBuffer> buffer = nil;
    size_t offset = 0;
    uint64_t gpuAddress = 0;
    void* cpuPtr = nullptr;
};

struct FramePacket {
    uint32_t slotIndex = 0;
    uint64_t timelineValue = 0;
    bool useMetal4 = false;

    // Metal 4 path
    id m4CmdBuf = nil;      // id<MTL4CommandBuffer>
    id m4Allocator = nil;   // id<MTL4CommandAllocator>
    id m4ArgTableV = nil;   // id<MTL4ArgumentTable>
    id m4ArgTableF = nil;   // id<MTL4ArgumentTable>
    id m4ArgTableC = nil;   // id<MTL4ArgumentTable>

    // Metal 3 path
    id<MTLCommandBuffer> m3CmdBuf = nil;

    // Optional GPU-to-GPU sync with MetalRender3D (GPU-Direct 2D+3D composition)
    uint64_t wait3dReadyVal = 0;
    int32_t signal3dSlot = -1;
};

struct PresentSubPacket {
    bool useMetal4 = false;
    id m4CmdBuf = nil;      // id<MTL4CommandBuffer>
    id m4ArgTableV = nil;   // id<MTL4ArgumentTable>
    id m4ArgTableF = nil;   // id<MTL4ArgumentTable>
    id<MTLCommandBuffer> m3CmdBuf = nil;
};

struct Frame3DPacket {
    uint64_t seq = 0;
    uint32_t slot = 0;
    bool useMetal4 = false;
    id m4CmdBuf = nil;      // id<MTL4CommandBuffer>
    id m4ArgTableV = nil;   // id<MTL4ArgumentTable>
    id m4ArgTableF = nil;   // id<MTL4ArgumentTable>
    id m4ArgTableC = nil;   // id<MTL4ArgumentTable>
    id<MTLCommandBuffer> m3CmdBuf = nil;
};

class MetalRuntime {
public:
    MetalRuntime() = default;
    ~MetalRuntime() { Shutdown(); }

    MetalRuntime(const MetalRuntime&) = delete;
    MetalRuntime& operator=(const MetalRuntime&) = delete;

    static void EnsureMetalFXLoaded() {
        static std::once_flag once;
        std::call_once(once, [] {
            dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
        });
    }

    static bool DeviceSupportsMetal4(id<MTLDevice> dev) {
        if (!dev) return false;
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if ([dev supportsFamily:MTLGPUFamilyMetal4] &&
                [dev respondsToSelector:@selector(newMTL4CommandQueue)]) {
                return true;
            }
        }
#endif
        return false;
    }

    static bool DeviceSupportsMetalFXSpatial(id<MTLDevice> dev) {
        if (!dev) return false;
        EnsureMetalFXLoaded();
        Class cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
        if (!cls) return false;
        if ([cls respondsToSelector:@selector(supportsDevice:)]) {
            return [cls supportsDevice:dev] != NO;
        }
        return false;
    }

    static bool DeviceSupportsMetalFXTemporal(id<MTLDevice> dev) {
        if (!dev) return false;
        EnsureMetalFXLoaded();
        Class cls = NSClassFromString(@"MTLFXTemporalScalerDescriptor");
        if (!cls) return false;
        if ([cls respondsToSelector:@selector(supportsDevice:)]) {
            return [cls supportsDevice:dev] != NO;
        }
        return false;
    }

    static bool DeviceSupportsMetalFXFrameInterp(id<MTLDevice> dev) {
        if (!dev) return false;
        EnsureMetalFXLoaded();
        if (@available(iOS 26.0, *)) {
            Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
            if (!cls) return false;
            if ([cls respondsToSelector:@selector(supportsDevice:)]) {
                return [cls supportsDevice:dev] != NO;
            }
        }
        return false;
    }

    bool Init(id<MTLDevice> dev) {
        if (!dev) return false;
        shutDown_.store(false, std::memory_order_release);
        device_ = dev;
        state3D_ = std::make_shared<State3D>();
        presentState_ = std::make_shared<PresentState>();
        overlapTracker_ = std::make_shared<OverlapTracker>();
        if (!feedbackGroup_) {
            feedbackGroup_ = dispatch_group_create();
        }

        // Always create Metal 3 queues (Present + dedicated 3D offscreen) so Metal 3 fallback works seamlessly.
        queue3_ = [device_ newCommandQueue];
        if (!queue3_) return false;
        queue3_.label = @"DesmumeMetal.Queue3";

        queue3D3_ = [device_ newCommandQueue];
        if (!queue3D3_) return false;
        queue3D3_.label = @"DesmumeMetal.3D.Queue3";

        timelineEvent_ = [device_ newSharedEvent];
        if (timelineEvent_) {
            timelineEvent_.label = @"DesmumeMetal.Timeline";
        }
        fiReadyEvent_ = [device_ newSharedEvent];
        if (fiReadyEvent_) {
            fiReadyEvent_.label = @"DesmumeMetal.FIReady";
        }
        for (uint32_t i = 0; i < kFiSnapSlots; ++i) {
            fiConsumedEvent_[i] = [device_ newSharedEvent];
            if (fiConsumedEvent_[i]) {
                fiConsumedEvent_[i].label = [NSString stringWithFormat:@"DesmumeMetal.FIConsumed.%u", i];
            }
            fiConsumedSeq_[i].store(0, std::memory_order_relaxed);
        }
        fiReadySeq_.store(0, std::memory_order_relaxed);
        lastWaitedFiReadyVal_ = 0;
        asyncPresSlotCursor_ = 0;
        asyncPresentHasInFlight_.store(false, std::memory_order_relaxed);

        gpu3dReadyEvent_ = [device_ newSharedEvent];
        if (gpu3dReadyEvent_) {
            gpu3dReadyEvent_.label = @"DesmumeMetal.3DReady";
        }
        gpu3dReadySeq_.store(0, std::memory_order_relaxed);
        for (uint32_t i = 0; i < k3DSlots; ++i) {
            gpu3dConsumedEvent_[i] = [device_ newSharedEvent];
            if (gpu3dConsumedEvent_[i]) {
                gpu3dConsumedEvent_[i].label = [NSString stringWithFormat:@"DesmumeMetal.3DConsumed.%u", i];
            }
            gpu3dConsumedSeq_[i].store(0, std::memory_order_relaxed);
            slot3DSeq_[i] = 0;
            uniform3DCursor_[i] = 0;
        }

        // Uniform ring buffer (shared memory)
        uniformRing_ = [device_ newBufferWithLength:kUniformRingSlotBytes * kFrameSlots
                                            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
        if (!uniformRing_) return false;
        uniformRing_.label = @"DesmumeMetal.UniformRing";
        uniformBasePtr_ = static_cast<uint8_t*>(uniformRing_.contents);
        uniformBaseGpu_ = uniformRing_.gpuAddress;

        for (uint32_t i = 0; i < k3DSlots; ++i) {
            uniform3D_[i] = [device_ newBufferWithLength:16u * 1024u
                                                 options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (!uniform3D_[i]) return false;
            uniform3D_[i].label = [NSString stringWithFormat:@"DesmumeMetal.3D.Uniform.%u", i];
            uniform3DPtr_[i] = static_cast<uint8_t*>(uniform3D_[i].contents);
            uniform3DGpu_[i] = uniform3D_[i].gpuAddress;
        }

        useMetal4_ = false;
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (DeviceSupportsMetal4(device_)) {
                NSError* err = nil;
                id<MTL4CommandQueue> q4 = [device_ newMTL4CommandQueue];
                id<MTL4CommandQueue> q3d4 = [device_ newMTL4CommandQueue];
                id<MTL4Compiler> comp4 = nil;
                if (q4 && q3d4) {
                    MTL4CompilerDescriptor* cdesc = [MTL4CompilerDescriptor new];
                    cdesc.label = @"DesmumeMetal.Compiler4";
                    comp4 = [device_ newCompilerWithDescriptor:cdesc error:&err];
                }
                id<MTLResidencySet> resSet = nil;
                if (q4 && q3d4 && comp4) {
                    MTLResidencySetDescriptor* rdesc = [MTLResidencySetDescriptor new];
                    rdesc.label = @"DesmumeMetal.Residency";
                    rdesc.initialCapacity = 512;
                    resSet = [device_ newResidencySetWithDescriptor:rdesc error:&err];
                }

                auto makeTable = [&](NSString* lbl) -> id<MTL4ArgumentTable> {
                    MTL4ArgumentTableDescriptor* tdesc = [MTL4ArgumentTableDescriptor new];
                    tdesc.label = lbl;
                    tdesc.maxBufferBindCount = 16;
                    tdesc.maxTextureBindCount = 16;
                    tdesc.maxSamplerStateBindCount = 8;
                    return [device_ newArgumentTableWithDescriptor:tdesc error:&err];
                };

                bool slotsOk = (q4 != nil && q3d4 != nil && comp4 != nil && resSet != nil);
                if (slotsOk) {
                    // Double-buffered dedicated offscreen 3D command allocators / CBs / argument tables
                    // (independent of Present waitForDrawable:, zero CPU stall between 2 in-flight 3D slots)
                    for (uint32_t i = 0; i < k3DSlots; ++i) {
                        MTL4CommandAllocatorDescriptor* d3d = [MTL4CommandAllocatorDescriptor new];
                        d3d.label = [NSString stringWithFormat:@"DesmumeMetal.3D.Alloc.%u", i];
                        m4Alloc3D_[i] = [device_ newCommandAllocatorWithDescriptor:d3d error:&err];
                        m4CmdBuf3D_[i] = [device_ newCommandBuffer];
                        if (m4CmdBuf3D_[i]) {
                            static_cast<id<MTL4CommandBuffer>>(m4CmdBuf3D_[i]).label =
                                [NSString stringWithFormat:@"DesmumeMetal.3D.CB4.%u", i];
                        }
                        m4ArgV3D_[i] = makeTable(@"DesmumeMetal.3D.ArgV");
                        m4ArgF3D_[i] = makeTable(@"DesmumeMetal.3D.ArgF");
                        m4ArgC3D_[i] = makeTable(@"DesmumeMetal.3D.ArgC");
                        if (!m4Alloc3D_[i] || !m4CmdBuf3D_[i] || !m4ArgV3D_[i] || !m4ArgF3D_[i] || !m4ArgC3D_[i]) {
                            slotsOk = false;
                            break;
                        }
                    }
                }
                if (slotsOk) {
                    for (uint32_t i = 0; i < kFrameSlots; ++i) {
                        MTL4CommandAllocatorDescriptor* adesc = [MTL4CommandAllocatorDescriptor new];
                        adesc.label = [NSString stringWithFormat:@"DesmumeMetal.Alloc.%u", i];
                        id<MTL4CommandAllocator> alloc = [device_ newCommandAllocatorWithDescriptor:adesc error:&err];
                        id<MTL4CommandBuffer> cb = [device_ newCommandBuffer];
                        if (cb) cb.label = [NSString stringWithFormat:@"DesmumeMetal.CB4.%u", i];

                        id<MTL4ArgumentTable> tv = makeTable(@"DesmumeMetal.ArgV");
                        id<MTL4ArgumentTable> tf = makeTable(@"DesmumeMetal.ArgF");
                        id<MTL4ArgumentTable> tc = makeTable(@"DesmumeMetal.ArgC");

                        // Dedicated split-CB present allocators/command buffers so MetalFX FI
                        // offscreen work runs immediately while CB 2 (mid) and CB 3 (native)
                        // acquire and present their drawables independently without stalling.
                        MTL4CommandAllocatorDescriptor* midDesc = [MTL4CommandAllocatorDescriptor new];
                        midDesc.label = [NSString stringWithFormat:@"DesmumeMetal.MidAlloc.%u", i];
                        id<MTL4CommandAllocator> midAlloc =
                            [device_ newCommandAllocatorWithDescriptor:midDesc error:&err];
                        id<MTL4CommandBuffer> midCb = [device_ newCommandBuffer];
                        if (midCb) midCb.label = [NSString stringWithFormat:@"DesmumeMetal.MidCB4.%u", i];
                        id<MTL4ArgumentTable> midTv = makeTable(@"DesmumeMetal.MidArgV");
                        id<MTL4ArgumentTable> midTf = makeTable(@"DesmumeMetal.MidArgF");

                        MTL4CommandAllocatorDescriptor* natDesc = [MTL4CommandAllocatorDescriptor new];
                        natDesc.label = [NSString stringWithFormat:@"DesmumeMetal.NatAlloc.%u", i];
                        id<MTL4CommandAllocator> natAlloc =
                            [device_ newCommandAllocatorWithDescriptor:natDesc error:&err];
                        id<MTL4CommandBuffer> natCb = [device_ newCommandBuffer];
                        if (natCb) natCb.label = [NSString stringWithFormat:@"DesmumeMetal.NatCB4.%u", i];
                        id<MTL4ArgumentTable> natTv = makeTable(@"DesmumeMetal.NatArgV");
                        id<MTL4ArgumentTable> natTf = makeTable(@"DesmumeMetal.NatArgF");

                        if (!alloc || !cb || !tv || !tf || !tc ||
                            !midAlloc || !midCb || !midTv || !midTf ||
                            !natAlloc || !natCb || !natTv || !natTf) {
                            slotsOk = false;
                            break;
                        }
                        m4Alloc_[i] = alloc;
                        m4CmdBuf_[i] = cb;
                        m4ArgV_[i] = tv;
                        m4ArgF_[i] = tf;
                        m4ArgC_[i] = tc;
                        m4MidAlloc_[i] = midAlloc;
                        m4MidCb_[i] = midCb;
                        m4MidArgV_[i] = midTv;
                        m4MidArgF_[i] = midTf;
                        m4NatAlloc_[i] = natAlloc;
                        m4NatCb_[i] = natCb;
                        m4NatArgV_[i] = natTv;
                        m4NatArgF_[i] = natTf;
                    }
                }

                if (slotsOk) {
                    queue4_ = q4;
                    queue3D4_ = q3d4;
                    compiler4_ = comp4;
                    residencySet_ = resSet;
                    [resSet addAllocation:uniformRing_];
                    for (uint32_t i = 0; i < k3DSlots; ++i) {
                        if (uniform3D_[i]) [resSet addAllocation:uniform3D_[i]];
                    }
                    // Temporary per-pass hardware GPU timestamp heaps (Metal 4, iOS 26+)
                    tsFreq_ = 0;
                    for (uint32_t i = 0; i < k3DSlots; ++i) tsHeap3D_[i] = nil;
                    for (uint32_t i = 0; i < kFrameSlots; ++i) tsHeapPres_[i] = nil;
                    if ([device_ respondsToSelector:@selector(queryTimestampFrequency)]) {
                        const uint64_t freq = [device_ queryTimestampFrequency];
                        if (freq > 0) {
                            MTL4CounterHeapDescriptor* chd = [MTL4CounterHeapDescriptor new];
                            chd.type = MTL4CounterHeapTypeTimestamp;
                            chd.count = kMaxDiagTsEntries;
                            bool heapsOk = true;
                            for (uint32_t i = 0; i < k3DSlots && heapsOk; ++i) {
                                NSError* che = nil;
                                id<MTL4CounterHeap> h = [device_ newCounterHeapWithDescriptor:chd error:&che];
                                if (!h) heapsOk = false;
                                else tsHeap3D_[i] = h;
                            }
                            for (uint32_t i = 0; i < kFrameSlots && heapsOk; ++i) {
                                NSError* che = nil;
                                id<MTL4CounterHeap> h = [device_ newCounterHeapWithDescriptor:chd error:&che];
                                if (!h) heapsOk = false;
                                else tsHeapPres_[i] = h;
                            }
                            if (heapsOk) {
                                tsFreq_ = freq;
                                for (uint32_t i = 0; i < k3DSlots; ++i) {
                                    if ([tsHeap3D_[i] conformsToProtocol:@protocol(MTLAllocation)]) {
                                        [resSet addAllocation:static_cast<id<MTLAllocation>>(tsHeap3D_[i])];
                                    }
                                }
                                for (uint32_t i = 0; i < kFrameSlots; ++i) {
                                    if ([tsHeapPres_[i] conformsToProtocol:@protocol(MTLAllocation)]) {
                                        [resSet addAllocation:static_cast<id<MTLAllocation>>(tsHeapPres_[i])];
                                    }
                                }
                            } else {
                                for (uint32_t i = 0; i < k3DSlots; ++i) tsHeap3D_[i] = nil;
                                for (uint32_t i = 0; i < kFrameSlots; ++i) tsHeapPres_[i] = nil;
                            }
                        }
                    }
                    [resSet commit];
                    [q4 addResidencySet:resSet];
                    [q3d4 addResidencySet:resSet];
                    useMetal4_ = true;

                    // Optional dedicated Metal 4 Present queue for decoupled 120 Hz CADisplayLink FI
                    // (1 drawable per 8.33 ms VSync, zero EmuThread nextDrawable stall, zero queue4_ stall).
                    id<MTL4CommandQueue> pq4 = [device_ newMTL4CommandQueue];
                    bool asyncOk = (pq4 != nil && fiReadyEvent_ != nil);
                    for (uint32_t i = 0; asyncOk && i < kFiSnapSlots; ++i) {
                        if (!fiConsumedEvent_[i]) asyncOk = false;
                    }
                    if (asyncOk) {
                        for (uint32_t i = 0; i < kFrameSlots; ++i) {
                            MTL4CommandAllocatorDescriptor* pdesc = [MTL4CommandAllocatorDescriptor new];
                            pdesc.label = [NSString stringWithFormat:@"DesmumeMetal.AsyncPresAlloc.%u", i];
                            asyncPresAlloc_[i] = [device_ newCommandAllocatorWithDescriptor:pdesc error:&err];
                            id<MTL4CommandBuffer> pcb = [device_ newCommandBuffer];
                            if (pcb) pcb.label = [NSString stringWithFormat:@"DesmumeMetal.AsyncPresCB4.%u", i];
                            asyncPresCb_[i] = pcb;
                            asyncPresArgV_[i] = makeTable(@"DesmumeMetal.AsyncPresArgV");
                            asyncPresArgF_[i] = makeTable(@"DesmumeMetal.AsyncPresArgF");
                            asyncPresRectBuf_[i] = [device_ newBufferWithLength:64 options:MTLResourceStorageModeShared];
                            if (asyncPresRectBuf_[i]) {
                                asyncPresRectBuf_[i].label =
                                    [NSString stringWithFormat:@"DesmumeMetal.AsyncPresRect.%u", i];
                            }
                            asyncPresSem_[i] = dispatch_semaphore_create(1);
                            if (!asyncPresAlloc_[i] || !asyncPresCb_[i] || !asyncPresArgV_[i] ||
                                !asyncPresArgF_[i] || !asyncPresRectBuf_[i] || !asyncPresSem_[i]) {
                                asyncOk = false;
                                break;
                            }
                        }
                    }
                    if (asyncOk) {
                        MTL4CommandAllocatorDescriptor* idesc = [MTL4CommandAllocatorDescriptor new];
                        idesc.label = @"DesmumeMetal.AsyncPresIdleAlloc";
                        asyncPresIdleAlloc_ = [device_ newCommandAllocatorWithDescriptor:idesc error:&err];
                        id<MTL4CommandBuffer> icb = [device_ newCommandBuffer];
                        if (icb) icb.label = @"DesmumeMetal.AsyncPresIdleCB4";
                        asyncPresIdleCb_ = icb;
                        asyncPresIdleSem_ = dispatch_semaphore_create(0);
                        if (!asyncPresIdleAlloc_ || !asyncPresIdleCb_ || !asyncPresIdleSem_) {
                            asyncOk = false;
                        }
                    }
                    if (asyncOk) {
                        for (uint32_t i = 0; i < kFrameSlots; ++i) {
                            if (asyncPresRectBuf_[i]) {
                                [resSet addAllocation:asyncPresRectBuf_[i]];
                            }
                        }
                        [resSet commit];
                        [pq4 addResidencySet:resSet];
                        presentQueue4_ = pq4;
                    } else {
                        presentQueue4_ = nil;
                        asyncPresIdleAlloc_ = nil;
                        asyncPresIdleCb_ = nil;
                        asyncPresIdleSem_ = nil;
                        for (uint32_t i = 0; i < kFrameSlots; ++i) {
                            asyncPresAlloc_[i] = nil;
                            asyncPresCb_[i] = nil;
                            asyncPresArgV_[i] = nil;
                            asyncPresArgF_[i] = nil;
                            asyncPresRectBuf_[i] = nil;
                            asyncPresSem_[i] = nil;
                        }
                    }
                } else {
                    for (uint32_t i = 0; i < k3DSlots; ++i) {
                        m4Alloc3D_[i] = nil;
                        m4CmdBuf3D_[i] = nil;
                        m4ArgV3D_[i] = nil;
                        m4ArgF3D_[i] = nil;
                        m4ArgC3D_[i] = nil;
                    }
                    for (uint32_t i = 0; i < kFrameSlots; ++i) {
                        m4Alloc_[i] = nil;
                        m4CmdBuf_[i] = nil;
                        m4ArgV_[i] = nil;
                        m4ArgF_[i] = nil;
                        m4ArgC_[i] = nil;
                        m4MidAlloc_[i] = nil;
                        m4MidCb_[i] = nil;
                        m4MidArgF_[i] = nil;
                        m4NatAlloc_[i] = nil;
                        m4NatCb_[i] = nil;
                        m4NatArgF_[i] = nil;
                    }
                }
            }
        }
#endif
        return true;
    }

    void Shutdown() {
        if (shutDown_.exchange(true, std::memory_order_acq_rel)) {
            return;
        }
        WaitIdle();
        std::lock_guard<std::mutex> lk(resMutex_);
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4CommandQueue> q4 = queue4_;
            id<MTL4CommandQueue> q3d4 = queue3D4_;
            id<MTL4CommandQueue> pq4 = presentQueue4_;
            id<MTLResidencySet> rs = residencySet_;
            if (q4) {
                for (id layerSetObj : attachedLayerSets_) {
                    if (layerSetObj) {
                        [q4 removeResidencySet:static_cast<id<MTLResidencySet>>(layerSetObj)];
                    }
                }
                if (rs) {
                    [q4 removeResidencySet:rs];
                }
            }
            if (pq4) {
                for (id layerSetObj : attachedLayerSets_) {
                    if (layerSetObj) {
                        [pq4 removeResidencySet:static_cast<id<MTLResidencySet>>(layerSetObj)];
                    }
                }
                if (rs) {
                    [pq4 removeResidencySet:rs];
                }
            }
            if (q3d4 && rs) {
                [q3d4 removeResidencySet:rs];
            }
        }
#endif
        retired_.clear();
        for (uint32_t i = 0; i < k3DSlots; ++i) {
            m4Alloc3D_[i] = nil;
            m4CmdBuf3D_[i] = nil;
            m4ArgV3D_[i] = nil;
            m4ArgF3D_[i] = nil;
            m4ArgC3D_[i] = nil;
            gpu3dConsumedEvent_[i] = nil;
        }
        gpu3dReadyEvent_ = nil;
        asyncPresIdleAlloc_ = nil;
        asyncPresIdleCb_ = nil;
        asyncPresIdleSem_ = nil;
        for (uint32_t i = 0; i < kFrameSlots; ++i) {
            m4Alloc_[i] = nil;
            m4CmdBuf_[i] = nil;
            m4ArgV_[i] = nil;
            m4ArgF_[i] = nil;
            m4ArgC_[i] = nil;
            m4MidAlloc_[i] = nil;
            m4MidCb_[i] = nil;
            m4MidArgV_[i] = nil;
            m4MidArgF_[i] = nil;
            m4NatAlloc_[i] = nil;
            m4NatCb_[i] = nil;
            m4NatArgV_[i] = nil;
            m4NatArgF_[i] = nil;
            asyncPresAlloc_[i] = nil;
            asyncPresCb_[i] = nil;
            asyncPresArgV_[i] = nil;
            asyncPresArgF_[i] = nil;
            asyncPresRectBuf_[i] = nil;
            asyncPresSem_[i] = nil;
        }
        for (uint32_t i = 0; i < kFiSnapSlots; ++i) {
            fiConsumedEvent_[i] = nil;
        }
        fiReadyEvent_ = nil;
        residencySet_ = nil;
        residencyDirty_ = false;
        attachedLayerSets_.clear();
        compiler4_ = nil;
        presentQueue4_ = nil;
        queue4_ = nil;
        queue3D4_ = nil;
        queue3_ = nil;
        queue3D3_ = nil;
        uniformRing_ = nil;
        uniformBasePtr_ = nullptr;
        uniformBaseGpu_ = 0;
        for (uint32_t i = 0; i < k3DSlots; ++i) {
            uniform3D_[i] = nil;
            uniform3DPtr_[i] = nullptr;
            uniform3DGpu_[i] = 0;
            uniform3DCursor_[i] = 0;
            slot3DSeq_[i] = 0;
        }
        timelineEvent_ = nil;
        device_ = nil;
        useMetal4_ = false;
    }

    id<MTLDevice> Device() const { return device_; }
    id<MTLCommandQueue> Queue3() const { return queue3_; }
    id Queue4() const { return queue4_; }
    id Compiler4() const { return compiler4_; }
    id ResidencySet() const { return residencySet_; }
    id<MTLSharedEvent> TimelineEvent() const { return timelineEvent_; }
    bool IsMetal4Active() const {
        return useMetal4_ && !shutDown_.load(std::memory_order_acquire) &&
               (!presentState_ || !presentState_->faulted.load(std::memory_order_acquire)) &&
               (!state3D_ || !state3D_->faulted.load(std::memory_order_acquire));
    }
    bool IsAsyncPresentReady() const {
        return IsMetal4Active() && (presentQueue4_ != nil) && (fiReadyEvent_ != nil);
    }
    uint64_t GetFiReadySignaledValue() const {
        return fiReadyEvent_ ? fiReadyEvent_.signaledValue : 0ull;
    }

    double LastGpuMs() const {
        return presentState_ ? presentState_->lastGpuMs.load(std::memory_order_relaxed) : 0.0;
    }
    double LastPresentRefGpuMs() const {
        if (!presentState_) return 0.0;
        const double composeMs = presentState_->lastComposeGpuMs.load(std::memory_order_relaxed);
        if (composeMs > 0.01 && composeMs < 200.0) {
            return composeMs;
        }
        return presentState_->lastGpuMs.load(std::memory_order_relaxed);
    }
    double Last3DGpuMs() const {
        return state3D_ ? state3D_->lastGpuMs.load(std::memory_order_relaxed) : 0.0;
    }

    RuntimeDiagSnapshot TakeDiagSnapshotAndResetMax() {
        RuntimeDiagSnapshot out{};
        if (state3D_) {
            out.gpu3dSumNs = state3D_->cbSumNs.load(std::memory_order_relaxed);
            out.gpu3dCount = state3D_->cbCount.load(std::memory_order_relaxed);
            out.gpu3dMaxNs = state3D_->cbMaxNs.exchange(0u, std::memory_order_relaxed);
            out.ts3DFrames = state3D_->tsFrames.load(std::memory_order_relaxed);
            for (size_t i = 0; i < size_t(Gpu3DPassStage::Count); ++i) {
                out.stage3DNs[i] = state3D_->stageNs[i].load(std::memory_order_relaxed);
            }
        }
        if (presentState_) {
            out.q4SumNs = presentState_->q4SumNs.load(std::memory_order_relaxed);
            out.q4Count = presentState_->q4Count.load(std::memory_order_relaxed);
            out.q4MaxNs = presentState_->q4MaxNs.exchange(0u, std::memory_order_relaxed);
            out.tsPresFrames = presentState_->tsFrames.load(std::memory_order_relaxed);
            for (size_t i = 0; i < size_t(GpuPresPassStage::Count); ++i) {
                out.stagePresNs[i] = presentState_->stageNs[i].load(std::memory_order_relaxed);
            }
        }
        if (overlapTracker_) {
            out.overlapSumNs = overlapTracker_->overlapSumNs.load(std::memory_order_relaxed);
            out.overlapCount = overlapTracker_->overlapCount.load(std::memory_order_relaxed);
        }
        out.tsAvailable = (useMetal4_ && tsFreq_ > 0 && tsHeap3D_[0] != nil && tsHeapPres_[0] != nil);
        return out;
    }

    int Begin3DGpuPass(Frame3DPacket& pkt, Gpu3DPassStage stage) {
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t slot = pkt.slot;
            if (!pkt.useMetal4 || !pkt.m4CmdBuf || slot >= k3DSlots || !tsHeap3D_[slot] || tsFreq_ == 0) {
                return -1;
            }
            DiagSpanList& list = slot3DSpans_[slot];
            if (!list.active || list.count >= kMaxDiagSpans || list.tsUsed + 2u > kMaxDiagTsEntries) {
                return -1;
            }
            const uint16_t startIdx = list.tsUsed;
            list.tsUsed += 2u;
            [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf)
                writeTimestampIntoHeap:static_cast<id<MTL4CounterHeap>>(tsHeap3D_[slot])
                               atIndex:startIdx];
            list.spans[list.count] = DiagSpan{uint8_t(stage), startIdx, uint16_t(startIdx + 1u)};
            return int(list.count++);
        }
#else
        (void)pkt; (void)stage;
#endif
        return -1;
    }

    void End3DGpuPass(Frame3DPacket& pkt, int token) {
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t slot = pkt.slot;
            if (token < 0 || !pkt.useMetal4 || !pkt.m4CmdBuf || slot >= k3DSlots || !tsHeap3D_[slot]) {
                return;
            }
            const DiagSpanList& list = slot3DSpans_[slot];
            if (uint32_t(token) >= list.count) return;
            [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf)
                writeTimestampIntoHeap:static_cast<id<MTL4CounterHeap>>(tsHeap3D_[slot])
                               atIndex:list.spans[token].endIdx];
        }
#else
        (void)pkt; (void)token;
#endif
    }

    int BeginPresGpuPass(FramePacket& pkt, GpuPresPassStage stage) {
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t slot = pkt.slotIndex;
            if (!pkt.useMetal4 || !pkt.m4CmdBuf || slot >= kFrameSlots || !tsHeapPres_[slot] || tsFreq_ == 0) {
                return -1;
            }
            DiagSpanList& list = slotPresSpans_[slot];
            if (!list.active || list.count >= kMaxDiagSpans || list.tsUsed + 2u > kMaxDiagTsEntries) {
                return -1;
            }
            const uint16_t startIdx = list.tsUsed;
            list.tsUsed += 2u;
            [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf)
                writeTimestampIntoHeap:static_cast<id<MTL4CounterHeap>>(tsHeapPres_[slot])
                               atIndex:startIdx];
            list.spans[list.count] = DiagSpan{uint8_t(stage), startIdx, uint16_t(startIdx + 1u)};
            return int(list.count++);
        }
#else
        (void)pkt; (void)stage;
#endif
        return -1;
    }

    void EndPresGpuPass(FramePacket& pkt, int token) {
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t slot = pkt.slotIndex;
            if (token < 0 || !pkt.useMetal4 || !pkt.m4CmdBuf || slot >= kFrameSlots || !tsHeapPres_[slot]) {
                return;
            }
            const DiagSpanList& list = slotPresSpans_[slot];
            if (uint32_t(token) >= list.count) return;
            [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf)
                writeTimestampIntoHeap:static_cast<id<MTL4CounterHeap>>(tsHeapPres_[slot])
                               atIndex:list.spans[token].endIdx];
        }
#else
        (void)pkt; (void)token;
#endif
    }

    void TrackResource(id<MTLAllocation> alloc) {
        if (!alloc || shutDown_.load(std::memory_order_acquire) || !IsMetal4Active()) return;
        if ([alloc conformsToProtocol:@protocol(MTLTexture)]) {
            id<MTLTexture> tex = static_cast<id<MTLTexture>>(alloc);
            if (tex.storageMode == MTLStorageModeMemoryless || tex.buffer != nil || tex.parentTexture != nil) {
                return;
            }
        }
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lk(resMutex_);
            id<MTLResidencySet> rs = residencySet_;
            if (rs) {
                [rs addAllocation:alloc];
                residencyDirty_ = true;
            }
        }
#endif
    }

    void UntrackAndDeferRelease(id<MTLAllocation> alloc) {
        if (!alloc || shutDown_.load(std::memory_order_acquire)) return;
        bool skipResidency = false;
        if ([alloc conformsToProtocol:@protocol(MTLTexture)]) {
            id<MTLTexture> tex = static_cast<id<MTLTexture>>(alloc);
            skipResidency = (tex.storageMode == MTLStorageModeMemoryless ||
                             tex.buffer != nil || tex.parentTexture != nil);
        }
        std::lock_guard<std::mutex> lk(resMutex_);
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTLResidencySet> rs = residencySet_;
            if (rs && useMetal4_ && !skipResidency) {
                [rs removeAllocation:alloc];
                residencyDirty_ = true;
            }
        }
#endif
        retired_.push_back({timelineSeq_.load(std::memory_order_relaxed) + 1u, alloc});
    }

    void AttachLayerResidency(CAMetalLayer* layer) {
        if (!layer || shutDown_.load(std::memory_order_acquire) || !IsMetal4Active()) return;
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if ([layer respondsToSelector:@selector(residencySet)]) {
                id<MTLResidencySet> layerSet = layer.residencySet;
                if (layerSet) {
                    std::lock_guard<std::mutex> lk(resMutex_);
                    id<MTL4CommandQueue> q4 = queue4_;
                    if (!q4) return;
                    bool exists = false;
                    for (id existing : attachedLayerSets_) {
                        if (existing == layerSet) {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) {
                        [q4 addResidencySet:layerSet];
                        if (presentQueue4_) {
                            [static_cast<id<MTL4CommandQueue>>(presentQueue4_) addResidencySet:layerSet];
                        }
                        attachedLayerSets_.push_back(layerSet);
                    }
                }
            }
        }
#endif
    }

    void DetachLayerResidency(CAMetalLayer* layer) {
        if (!layer) return;
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if ([layer respondsToSelector:@selector(residencySet)]) {
                id<MTLResidencySet> layerSet = layer.residencySet;
                if (layerSet) {
                    std::lock_guard<std::mutex> lk(resMutex_);
                    id<MTL4CommandQueue> q4 = queue4_;
                    for (auto it = attachedLayerSets_.begin(); it != attachedLayerSets_.end(); ++it) {
                        if (*it == layerSet) {
                            if (q4) {
                                [q4 removeResidencySet:layerSet];
                            }
                            if (presentQueue4_) {
                                [static_cast<id<MTL4CommandQueue>>(presentQueue4_) removeResidencySet:layerSet];
                            }
                            attachedLayerSets_.erase(it);
                            break;
                        }
                    }
                }
            }
        }
#endif
    }

    void CommitResidencyIfNeeded() {
        if (shutDown_.load(std::memory_order_acquire)) return;
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lk(resMutex_);
            if (residencyDirty_ && residencySet_) {
                [static_cast<id<MTLResidencySet>>(residencySet_) commit];
                residencyDirty_ = false;
            }
        }
#endif
    }

    void DrainRetired() {
        const uint64_t completed = timelineEvent_ ? timelineEvent_.signaledValue : timelineSeq_.load();
        std::lock_guard<std::mutex> lk(resMutex_);
        retired_.erase(
            std::remove_if(retired_.begin(), retired_.end(),
                           [completed](const RetiredItem& item) { return item.retireAfter <= completed; }),
            retired_.end());
    }

    bool Is3DComplete(uint64_t targetSeq) const {
        if (targetSeq == 0 || !state3D_) return true;
        return state3D_->doneSeqAtomic.load(std::memory_order_acquire) >= targetSeq;
    }

    void Wait3D(uint64_t targetSeq, uint32_t timeoutMs = 250u) {
        if (targetSeq == 0 || !state3D_) return;
        if (state3D_->doneSeqAtomic.load(std::memory_order_acquire) >= targetSeq) return;
        std::unique_lock<std::mutex> lk(state3D_->mtx);
        state3D_->cv.wait_for(lk, std::chrono::milliseconds(timeoutMs), [&] {
            return state3D_->doneSeq >= targetSeq;
        });
    }

    bool IsTimelineComplete(uint64_t targetVal) const {
        if (targetVal == 0 || !timelineEvent_) return true;
        return timelineEvent_.signaledValue >= targetVal;
    }

    void WaitTimelineValue(uint64_t targetVal, uint32_t timeoutMs = 250u) {
        if (targetVal == 0 || !timelineEvent_) return;
        if (timelineEvent_.signaledValue >= targetVal) return;
        const uint64_t startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        const uint64_t limitNs = uint64_t(timeoutMs) * 1000000ull;
        while (timelineEvent_.signaledValue < targetVal) {
            if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startNs) > limitNs) {
                break;
            }
            struct timespec ts{0, 150000};
            nanosleep(&ts, nullptr);
        }
    }

    void WaitTimelineLag(uint64_t maxInFlight) {
        if (!timelineEvent_ || maxInFlight == 0) return;
        const uint64_t cur = timelineSeq_.load(std::memory_order_acquire);
        if (cur < maxInFlight) return;
        const uint64_t target = cur - maxInFlight + 1u;
        if (timelineEvent_.signaledValue >= target) return;
        const uint64_t startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (timelineEvent_.signaledValue < target) {
            if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startNs) > 250000000ull) {
                break;
            }
            struct timespec ts{0, 200000};
            nanosleep(&ts, nullptr);
        }
    }

    void WaitAsyncPresentIdle() {
        if (!useMetal4_ || !presentQueue4_) return;
        if (!asyncPresentHasInFlight_.exchange(false, std::memory_order_acq_rel)) return;
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> opLk(asyncIdleMutex_);
            id<MTL4CommandAllocator> alloc = asyncPresIdleAlloc_;
            id<MTL4CommandBuffer> cb = asyncPresIdleCb_;
            dispatch_semaphore_t doneSem = asyncPresIdleSem_;
            dispatch_group_t fbGroup = feedbackGroup_;
            if (!alloc || !cb || !doneSem) return;
            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            [cb endCommandBuffer];

            if (fbGroup) dispatch_group_enter(fbGroup);
            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                (void)feedback;
                dispatch_semaphore_signal(doneSem);
                if (fbGroup) dispatch_group_leave(fbGroup);
            }];
            {
                std::lock_guard<std::mutex> clk(commitMutex_);
                CommitResidencyIfNeeded();
                id<MTL4CommandBuffer> cbs[1] = { cb };
                [static_cast<id<MTL4CommandQueue>>(presentQueue4_) commit:cbs count:1 options:opts];
            }
            dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, 500LL * NSEC_PER_MSEC));
        }
#endif
    }

    void WaitIdle() {
        if (nextSeq3D_ > 0) {
            Wait3D(nextSeq3D_, 500u);
        }
        WaitAsyncPresentIdle();
        const uint64_t target = timelineSeq_.load(std::memory_order_acquire);
        if (target > 0 && timelineEvent_) {
            const uint64_t startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            while (timelineEvent_.signaledValue < target) {
                if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startNs) > 500000000ull) {
                    break;
                }
                struct timespec ts{0, 250000}; // 0.25 ms
                nanosleep(&ts, nullptr);
            }
        }
        // Wait for Apple Metal 4 CPU feedback/completion handlers to drain before tearing down
        // queues, residency sets, or the enclosing runtime instance.
        if (feedbackGroup_) {
            dispatch_group_wait(feedbackGroup_, dispatch_time(DISPATCH_TIME_NOW, 500LL * NSEC_PER_MSEC));
        }
        DrainRetired();
    }

    void Wait3DSlot(uint32_t slot, uint32_t timeoutMs = 250u) {
        slot %= k3DSlots;
        const uint64_t targetSeq = slot3DSeq_[slot];
        if (targetSeq == 0 || Is3DComplete(targetSeq)) return;
        Wait3D(targetSeq, timeoutMs);
    }

    // Dedicated independent offscreen 3D frame lifecycle: double-buffered by slot (0/1) so
    // queue3D4_ overlaps seamlessly with Present on queue4_ with zero CPU stall.
    Frame3DPacket Begin3DFrame(uint32_t slot = 0, NSString* label = @"DesmumeMetal.3D") {
        Frame3DPacket pkt{};
        if (shutDown_.load(std::memory_order_acquire)) return pkt;
        slot %= k3DSlots;
        Wait3DSlot(slot, 250u);
        pkt.slot = slot;
        pkt.seq = ++nextSeq3D_;
        uniform3DCursor_[slot] = 0;

#if DM_HAS_METAL4_SDK
        if (IsMetal4Active() && queue3D4_ && m4Alloc3D_[slot] && m4CmdBuf3D_[slot]) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandAllocator> alloc = m4Alloc3D_[slot];
                id<MTL4CommandBuffer> cb = m4CmdBuf3D_[slot];
                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];
                if (label) cb.label = label;
                if (residencySet_) {
                    [cb useResidencySet:residencySet_];
                }
                pkt.useMetal4 = true;
                pkt.m4CmdBuf = cb;
                pkt.m4ArgTableV = m4ArgV3D_[slot];
                pkt.m4ArgTableF = m4ArgF3D_[slot];
                pkt.m4ArgTableC = m4ArgC3D_[slot];
                slot3DSpans_[slot] = DiagSpanList{};
                if (tsHeap3D_[slot] && tsFreq_ > 0) {
                    [static_cast<id<MTL4CounterHeap>>(tsHeap3D_[slot])
                        invalidateCounterRange:NSMakeRange(0, kMaxDiagTsEntries)];
                    slot3DSpans_[slot].active = true;
                }
                return pkt;
            }
        }
#endif
        pkt.useMetal4 = false;
        pkt.m3CmdBuf = [queue3D3_ commandBuffer];
        if (pkt.m3CmdBuf && label) pkt.m3CmdBuf.label = label;
        if (pkt.m3CmdBuf && gpu3dConsumedEvent_[slot]) {
            const uint64_t needConsumed = gpu3dConsumedSeq_[slot].load(std::memory_order_acquire);
            if (needConsumed > 0 && gpu3dConsumedEvent_[slot].signaledValue < needConsumed) {
                [pkt.m3CmdBuf encodeWaitForEvent:gpu3dConsumedEvent_[slot] value:needConsumed];
            }
        }
        return pkt;
    }

    UniformSlice Alloc3DUniform(uint32_t slot, size_t bytes, size_t align = 256) {
        UniformSlice out{};
        slot %= k3DSlots;
        if (!uniform3D_[slot] || bytes == 0) return out;
        const size_t mask = align - 1u;
        const size_t cur = (uniform3DCursor_[slot] + mask) & ~mask;
        if (cur + bytes > uniform3D_[slot].length) return out;
        uniform3DCursor_[slot] = cur + bytes;
        out.buffer = uniform3D_[slot];
        out.offset = cur;
        out.gpuAddress = uniform3DGpu_[slot] + cur;
        out.cpuPtr = uniform3DPtr_[slot] + cur;
        return out;
    }

    void Commit3DFrame(Frame3DPacket& pkt, uint64_t* outReadyVal = nullptr) {
        std::shared_ptr<State3D> st = state3D_;
        dispatch_group_t fbGroup = feedbackGroup_;
        const uint64_t seq = pkt.seq;
        const uint32_t slot = pkt.slot % k3DSlots;
        slot3DSeq_[slot] = seq;
        const uint64_t readyVal = gpu3dReadySeq_.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        if (outReadyVal) *outReadyVal = readyVal;
#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && pkt.m4CmdBuf && queue3D4_) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandBuffer> cb = pkt.m4CmdBuf;
                id<MTL4CommandQueue> q3d = queue3D4_;
                pkt.m4CmdBuf = nil;
                [cb endCommandBuffer];

                if (fbGroup) dispatch_group_enter(fbGroup);
                std::shared_ptr<OverlapTracker> ovl = overlapTracker_;
                const DiagSpanList tsSnap = slot3DSpans_[slot];
                slot3DSpans_[slot] = DiagSpanList{};
                id heapObj = (tsSnap.active && tsSnap.count > 0) ? tsHeap3D_[slot] : nil;
                const uint64_t freq = tsFreq_;
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                    if (st) {
                        if (feedback.error != nil) {
                            st->faulted.store(true, std::memory_order_release);
                        }
                        const CFTimeInterval dt = feedback.GPUEndTime - feedback.GPUStartTime;
                        if (dt > 0.0 && dt < 1.0) {
                            const uint64_t ns = uint64_t(dt * 1e9);
                            st->lastGpuMs.store(dt * 1000.0, std::memory_order_relaxed);
                            st->cbSumNs.fetch_add(ns, std::memory_order_relaxed);
                            st->cbCount.fetch_add(1u, std::memory_order_relaxed);
                            UpdateMaxAtomic(st->cbMaxNs, ns);
                            if (ovl) {
                                ovl->Record3D(feedback.GPUStartTime, feedback.GPUEndTime);
                            }
                        }
                        if (heapObj && freq > 0 && tsSnap.tsUsed > 0 && tsSnap.count > 0) {
                            @autoreleasepool {
                                NSData* data = [static_cast<id<MTL4CounterHeap>>(heapObj)
                                    resolveCounterRange:NSMakeRange(0, tsSnap.tsUsed)];
                                if (data && data.length >= size_t(tsSnap.tsUsed) * sizeof(MTL4TimestampHeapEntry)) {
                                    const auto* entries =
                                        reinterpret_cast<const MTL4TimestampHeapEntry*>(data.bytes);
                                    const double ticksToNs = 1e9 / double(freq);
                                    bool anyValid = false;
                                    for (uint32_t i = 0; i < tsSnap.count; ++i) {
                                        const auto& sp = tsSnap.spans[i];
                                        if (sp.startIdx < tsSnap.tsUsed && sp.endIdx < tsSnap.tsUsed &&
                                            sp.stage < uint8_t(Gpu3DPassStage::Count)) {
                                            const uint64_t t0 = entries[sp.startIdx].timestamp;
                                            const uint64_t t1 = entries[sp.endIdx].timestamp;
                                            if (t0 != 0 && t1 > t0) {
                                                st->stageNs[sp.stage].fetch_add(
                                                    uint64_t(double(t1 - t0) * ticksToNs),
                                                    std::memory_order_relaxed);
                                                anyValid = true;
                                            }
                                        }
                                    }
                                    if (anyValid) {
                                        st->tsFrames.fetch_add(1u, std::memory_order_relaxed);
                                    }
                                }
                            }
                        }
                        {
                            std::lock_guard<std::mutex> lk(st->mtx);
                            if (seq > st->doneSeq) {
                                st->doneSeq = seq;
                                st->doneSeqAtomic.store(seq, std::memory_order_release);
                            }
                        }
                        st->cv.notify_all();
                    }
                    if (fbGroup) dispatch_group_leave(fbGroup);
                }];

                {
                    std::lock_guard<std::mutex> clk(commitMutex_);
                    CommitResidencyIfNeeded();
                    if (gpu3dConsumedEvent_[slot]) {
                        const uint64_t needConsumed = gpu3dConsumedSeq_[slot].load(std::memory_order_acquire);
                        if (needConsumed > 0 && gpu3dConsumedEvent_[slot].signaledValue < needConsumed) {
                            [q3d waitForEvent:gpu3dConsumedEvent_[slot] value:needConsumed];
                        }
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q3d commit:cbs count:1 options:opts];
                    if (gpu3dReadyEvent_) {
                        [q3d signalEvent:gpu3dReadyEvent_ value:readyVal];
                    }
                }
                return;
            }
        }
#endif
        if (pkt.m3CmdBuf) {
            id<MTLCommandBuffer> cb = pkt.m3CmdBuf;
            pkt.m3CmdBuf = nil;
            if (fbGroup) dispatch_group_enter(fbGroup);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
                if (st) {
                    const CFTimeInterval dt = doneCb.GPUEndTime - doneCb.GPUStartTime;
                    if (dt > 0.0 && dt < 1.0) {
                        st->lastGpuMs.store(dt * 1000.0, std::memory_order_relaxed);
                    }
                    {
                        std::lock_guard<std::mutex> lk(st->mtx);
                        if (seq > st->doneSeq) {
                            st->doneSeq = seq;
                            st->doneSeqAtomic.store(seq, std::memory_order_release);
                        }
                    }
                    st->cv.notify_all();
                }
                if (fbGroup) dispatch_group_leave(fbGroup);
            }];
            if (gpu3dReadyEvent_) {
                [cb encodeSignalEvent:gpu3dReadyEvent_ value:readyVal];
            }
            [cb commit];
        } else if (st) {
            {
                std::lock_guard<std::mutex> lk(st->mtx);
                if (seq > st->doneSeq) {
                    st->doneSeq = seq;
                    st->doneSeqAtomic.store(seq, std::memory_order_release);
                }
            }
            st->cv.notify_all();
        }
    }

    // Registers a GPU-to-GPU dependency so Present waits for queue3D4_ to finish slot3D
    // before sampling it, and signals gpu3dConsumedEvent_[slot3D] once Present finishes reading it.
    void EncodeWaitFor3D(FramePacket& pkt, uint64_t readyVal, int32_t slot3D) {
        if (readyVal == 0 || slot3D < 0 || uint32_t(slot3D) >= k3DSlots) return;
        pkt.wait3dReadyVal = readyVal;
        pkt.signal3dSlot = slot3D;
        if (!pkt.useMetal4 && pkt.m3CmdBuf && gpu3dReadyEvent_) {
            if (gpu3dReadyEvent_.signaledValue < readyVal) {
                [pkt.m3CmdBuf encodeWaitForEvent:gpu3dReadyEvent_ value:readyVal];
            }
        }
    }

    FramePacket BeginFrame(NSString* label = @"DesmumeMetal.Frame") {
        FramePacket pkt{};
        if (shutDown_.load(std::memory_order_acquire)) return pkt;
        const uint32_t slot = nextSlot_ % kFrameSlots;
        nextSlot_++;
        pkt.slotIndex = slot;

        // Wait until this slot's previous submission completed on GPU.
        const uint64_t prevVal = slotFence_[slot];
        if (prevVal > 0 && timelineEvent_) {
            const uint64_t startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            while (timelineEvent_.signaledValue < prevVal) {
                if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startNs) > 250000000ull) {
                    break;
                }
                struct timespec ts{0, 200000};
                nanosleep(&ts, nullptr);
            }
        }
        DrainRetired();

        uniformCursor_[slot] = 0;
        pkt.timelineValue = timelineSeq_.fetch_add(1, std::memory_order_acq_rel) + 1u;
        if (presentState_) {
            presentState_->frameGpuNs[pkt.timelineValue & 15u].store(0, std::memory_order_relaxed);
        }

#if DM_HAS_METAL4_SDK
        if (IsMetal4Active()) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandAllocator> alloc = m4Alloc_[slot];
                id<MTL4CommandBuffer> cb = m4CmdBuf_[slot];
                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];
                if (label) cb.label = label;
                if (residencySet_) {
                    [cb useResidencySet:residencySet_];
                }
                pkt.useMetal4 = true;
                pkt.m4Allocator = alloc;
                pkt.m4CmdBuf = cb;
                pkt.m4ArgTableV = m4ArgV_[slot];
                pkt.m4ArgTableF = m4ArgF_[slot];
                pkt.m4ArgTableC = m4ArgC_[slot];
                slotPresSpans_[slot] = DiagSpanList{};
                if (tsHeapPres_[slot] && tsFreq_ > 0 && presentState_ &&
                    !presentState_->presTsBusy[slot].load(std::memory_order_acquire)) {
                    [static_cast<id<MTL4CounterHeap>>(tsHeapPres_[slot])
                        invalidateCounterRange:NSMakeRange(0, kMaxDiagTsEntries)];
                    slotPresSpans_[slot].active = true;
                }
                return pkt;
            }
        }
#endif
        pkt.useMetal4 = false;
        pkt.m3CmdBuf = [queue3_ commandBuffer];
        if (pkt.m3CmdBuf && label) pkt.m3CmdBuf.label = label;
        return pkt;
    }

    UniformSlice AllocUniform(uint32_t slot, size_t bytes, size_t align = 256) {
        UniformSlice out{};
        if (!uniformRing_ || slot >= kFrameSlots || bytes == 0) return out;
        const size_t mask = align - 1u;
        const size_t cur = (uniformCursor_[slot] + mask) & ~mask;
        if (cur + bytes > kUniformRingSlotBytes) return out;
        uniformCursor_[slot] = cur + bytes;
        const size_t totalOff = size_t(slot) * kUniformRingSlotBytes + cur;
        out.buffer = uniformRing_;
        out.offset = totalOff;
        out.gpuAddress = uniformBaseGpu_ + totalOff;
        out.cpuPtr = uniformBasePtr_ + totalOff;
        return out;
    }

    // Decoupled Metal 4 Offscreen FI submit: commits Spatial + Compose + Optical Flow + MetalFX FI
    // on queue4_ WITHOUT any waitForDrawable:, waits on fiConsumedEvent_[snapIdx] if needed, signals
    // fiReadyEvent_ for the async 120 Hz CADisplayLink presentQueue4_, and signals timelineEvent_.
    bool CommitOffscreenAndSignalFiReady(FramePacket& pkt,
                                         uint32_t snapIdx,
                                         uint64_t waitConsumedVal,
                                         uint64_t& outReadyVal) {
        outReadyVal = 0;
#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && pkt.m4CmdBuf && queue4_ && fiReadyEvent_ && snapIdx < kFiSnapSlots) {
            if (@available(iOS 26.0, *)) {
                slotFence_[pkt.slotIndex] = pkt.timelineValue;
                std::shared_ptr<PresentState> ps = presentState_;
                dispatch_group_t fbGroup = feedbackGroup_;
                const uint32_t bucket = uint32_t(pkt.timelineValue & 15u);

                id<MTL4CommandBuffer> cb = pkt.m4CmdBuf;
                id<MTL4CommandQueue> q4 = queue4_;
                pkt.m4CmdBuf = nil;
                [cb endCommandBuffer];

                if (fbGroup) dispatch_group_enter(fbGroup);
                std::shared_ptr<OverlapTracker> ovl = overlapTracker_;
                const uint32_t presSlot = pkt.slotIndex;
                const DiagSpanList tsSnap = (presSlot < kFrameSlots) ? slotPresSpans_[presSlot] : DiagSpanList{};
                if (presSlot < kFrameSlots) slotPresSpans_[presSlot] = DiagSpanList{};
                id heapObj = (presSlot < kFrameSlots && tsSnap.active && tsSnap.count > 0) ? tsHeapPres_[presSlot] : nil;
                const uint64_t freq = tsFreq_;
                if (heapObj && ps) {
                    ps->presTsBusy[presSlot].store(true, std::memory_order_release);
                }
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                    if (ps) {
                        if (feedback.error != nil) {
                            ps->faulted.store(true, std::memory_order_release);
                        }
                        const CFTimeInterval dt = feedback.GPUEndTime - feedback.GPUStartTime;
                        if (dt > 0.0 && dt < 1.0) {
                            const uint64_t ns = uint64_t(dt * 1e9);
                            const uint64_t totalNs =
                                ps->frameGpuNs[bucket].fetch_add(ns, std::memory_order_relaxed) + ns;
                            ps->lastGpuMs.store(double(totalNs) * 1e-6, std::memory_order_relaxed);
                            ps->q4SumNs.fetch_add(ns, std::memory_order_relaxed);
                            ps->q4Count.fetch_add(1u, std::memory_order_relaxed);
                            UpdateMaxAtomic(ps->q4MaxNs, ns);
                            if (ovl) {
                                ovl->AccumulatePresentOverlap(feedback.GPUStartTime, feedback.GPUEndTime);
                            }
                        }
                        if (heapObj) {
                            ResolvePresDiagHeap(ps, heapObj, freq, tsSnap);
                            ps->presTsBusy[presSlot].store(false, std::memory_order_release);
                        }
                    }
                    if (fbGroup) dispatch_group_leave(fbGroup);
                }];

                const uint64_t readyVal = fiReadySeq_.fetch_add(1u, std::memory_order_acq_rel) + 1u;
                const uint64_t wait3dVal = pkt.wait3dReadyVal;
                const int32_t sig3dSlot = pkt.signal3dSlot;
                pkt.wait3dReadyVal = 0;
                pkt.signal3dSlot = -1;
                {
                    std::lock_guard<std::mutex> clk(commitMutex_);
                    CommitResidencyIfNeeded();
                    if (wait3dVal > 0 && gpu3dReadyEvent_ && gpu3dReadyEvent_.signaledValue < wait3dVal) {
                        [q4 waitForEvent:gpu3dReadyEvent_ value:wait3dVal];
                    }
                    if (fiConsumedEvent_[snapIdx]) {
                        const uint64_t latestQueued = fiConsumedSeq_[snapIdx].load(std::memory_order_acquire);
                        const uint64_t needVal = std::max(waitConsumedVal, latestQueued);
                        if (needVal > 0 && fiConsumedEvent_[snapIdx].signaledValue < needVal) {
                            [q4 waitForEvent:fiConsumedEvent_[snapIdx] value:needVal];
                        }
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q4 commit:cbs count:1 options:opts];
                    if (sig3dSlot >= 0 && uint32_t(sig3dSlot) < k3DSlots && gpu3dConsumedEvent_[sig3dSlot]) {
                        const uint64_t cv = gpu3dConsumedSeq_[sig3dSlot].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                        [q4 signalEvent:gpu3dConsumedEvent_[sig3dSlot] value:cv];
                    }
                    [q4 signalEvent:fiReadyEvent_ value:readyVal];
                    if (timelineEvent_) {
                        [q4 signalEvent:timelineEvent_ value:pkt.timelineValue];
                    }
                }
                outReadyVal = readyVal;
                return true;
            }
        }
#endif
        (void)pkt;
        (void)snapIdx;
        (void)waitConsumedVal;
        return false;
    }

    // Dedicated Metal 4 CADisplayLink 120 Hz Present pass (1 single drawable per 8.33 ms VSync):
    // copies Mid (cutBuf != nil) or crisp Native (cutBuf == nil) on isolated presentQueue4_,
    // synchronized GPU-to-GPU with queue4_ via fiReadyEvent_ and fiConsumedEvent_[snapIdx].
    bool SubmitAsyncPresentPass(id<CAMetalDrawable> drawable,
                                id<MTLRenderPipelineState> pso,
                                id<MTLTexture> tex0,
                                id<MTLTexture> tex1,
                                id<MTLBuffer> cutBuf,
                                const float rectNdc[4],
                                uint64_t waitReadyVal,
                                uint32_t snapIdx,
                                uint64_t& outConsumedVal,
                                const std::atomic<uint64_t>* liveSeqPtr = nullptr,
                                uint64_t expectedSeq = 0) {
        outConsumedVal = 0;
        if (shutDown_.load(std::memory_order_acquire) || !IsAsyncPresentReady() ||
            !drawable || !drawable.texture || !pso || !tex0 || !rectNdc || snapIdx >= kFiSnapSlots) {
            return false;
        }
        if (liveSeqPtr && liveSeqPtr->load(std::memory_order_acquire) != expectedSeq) {
            return false;
        }
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            const uint32_t psSlot = asyncPresSlotCursor_ % kFrameSlots;
            asyncPresSlotCursor_ = (psSlot + 1u) % kFrameSlots;
            dispatch_semaphore_t sem = asyncPresSem_[psSlot];
            id<MTL4CommandAllocator> alloc = asyncPresAlloc_[psSlot];
            id<MTL4CommandBuffer> cb = asyncPresCb_[psSlot];
            id<MTL4ArgumentTable> tv = asyncPresArgV_[psSlot];
            id<MTL4ArgumentTable> tf = asyncPresArgF_[psSlot];
            id<MTLBuffer> rectBuf = asyncPresRectBuf_[psSlot];
            if (!sem || !alloc || !cb || !tv || !tf || !rectBuf) return false;

            if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 250LL * NSEC_PER_MSEC)) != 0) {
                return false;
            }
            if (liveSeqPtr && liveSeqPtr->load(std::memory_order_acquire) != expectedSeq) {
                dispatch_semaphore_signal(sem);
                return false;
            }

            std::memcpy(rectBuf.contents, rectNdc, sizeof(float) * 4u);

            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            if (residencySet_) {
                [cb useResidencySet:residencySet_];
            }

            MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (enc) {
                enc.label = cutBuf ? @"DesmumeMetal.AsyncFG.Mid4" : @"DesmumeMetal.AsyncFG.Nat4";
                [enc setRenderPipelineState:pso];
                [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                [tv setAddress:rectBuf.gpuAddress atIndex:0];
                [tf setTexture:tex0.gpuResourceID atIndex:0];
                if (tex1) {
                    [tf setTexture:tex1.gpuResourceID atIndex:1];
                }
                if (cutBuf) {
                    [tf setAddress:cutBuf.gpuAddress atIndex:0];
                }
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                [enc endEncoding];
            }
            [cb endCommandBuffer];

            std::shared_ptr<PresentState> ps = presentState_;
            dispatch_group_t fbGroup = feedbackGroup_;
            if (fbGroup) dispatch_group_enter(fbGroup);
            MTL4CommitOptions* opts = [MTL4CommitOptions new];
            [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                if (ps && feedback.error != nil) {
                    ps->faulted.store(true, std::memory_order_release);
                }
                dispatch_semaphore_signal(sem);
                if (fbGroup) dispatch_group_leave(fbGroup);
            }];

            uint64_t consumedVal = 0;
            bool aborted = false;
            {
                std::lock_guard<std::mutex> clk(commitMutex_);
                id<MTL4CommandQueue> pq = presentQueue4_;
                if (!pq || (liveSeqPtr && liveSeqPtr->load(std::memory_order_acquire) != expectedSeq)) {
                    aborted = true;
                } else {
                    CommitResidencyIfNeeded();
                    if (waitReadyVal > lastWaitedFiReadyVal_ && fiReadyEvent_) {
                        if (fiReadyEvent_.signaledValue < waitReadyVal) {
                            [pq waitForEvent:fiReadyEvent_ value:waitReadyVal];
                        }
                        lastWaitedFiReadyVal_ = waitReadyVal;
                    }
                    [pq waitForDrawable:drawable];
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [pq commit:cbs count:1 options:opts];
                    [pq signalDrawable:drawable];
                    if (fiConsumedEvent_[snapIdx]) {
                        consumedVal = fiConsumedSeq_[snapIdx].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                        [pq signalEvent:fiConsumedEvent_[snapIdx] value:consumedVal];
                    }
                    asyncPresentHasInFlight_.store(true, std::memory_order_release);
                }
            }
            if (aborted) {
                dispatch_semaphore_signal(sem);
                if (fbGroup) dispatch_group_leave(fbGroup);
                return false;
            }
            [drawable present];
            outConsumedVal = consumedVal;
            return true;
        }
#endif
        return false;
    }

    // Split-CB Step 1: submit offscreen passes (Spatial + Compose + Optical Flow + MetalFX FI)
    // BEFORE [CAMetalLayer nextDrawable] so the GPU runs them immediately without waiting on
    // any display drawable. Caller must finalize the slot via CommitPresentSubPacket(..., true)
    // or FinalizeSplitPacketNoDrawable(pkt).
    void CommitOffscreenSplit(FramePacket& pkt) {
        std::shared_ptr<PresentState> ps = presentState_;
        dispatch_group_t fbGroup = feedbackGroup_;
        const uint32_t bucket = uint32_t(pkt.timelineValue & 15u);
#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && pkt.m4CmdBuf && queue4_) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandBuffer> cb = pkt.m4CmdBuf;
                id<MTL4CommandQueue> q4 = queue4_;
                pkt.m4CmdBuf = nil;
                [cb endCommandBuffer];

                if (fbGroup) dispatch_group_enter(fbGroup);
                std::shared_ptr<OverlapTracker> ovl = overlapTracker_;
                const uint32_t presSlot = pkt.slotIndex;
                const DiagSpanList tsSnap = (presSlot < kFrameSlots) ? slotPresSpans_[presSlot] : DiagSpanList{};
                if (presSlot < kFrameSlots) slotPresSpans_[presSlot] = DiagSpanList{};
                id heapObj = (presSlot < kFrameSlots && tsSnap.active && tsSnap.count > 0) ? tsHeapPres_[presSlot] : nil;
                const uint64_t freq = tsFreq_;
                if (heapObj && ps) {
                    ps->presTsBusy[presSlot].store(true, std::memory_order_release);
                }
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                    if (ps) {
                        if (feedback.error != nil) {
                            ps->faulted.store(true, std::memory_order_release);
                        }
                        const CFTimeInterval dt = feedback.GPUEndTime - feedback.GPUStartTime;
                        if (dt > 0.0 && dt < 1.0) {
                            const uint64_t ns = uint64_t(dt * 1e9);
                            const uint64_t totalNs =
                                ps->frameGpuNs[bucket].fetch_add(ns, std::memory_order_relaxed) + ns;
                            ps->lastGpuMs.store(double(totalNs) * 1e-6, std::memory_order_relaxed);
                            ps->q4SumNs.fetch_add(ns, std::memory_order_relaxed);
                            ps->q4Count.fetch_add(1u, std::memory_order_relaxed);
                            UpdateMaxAtomic(ps->q4MaxNs, ns);
                            if (ovl) {
                                ovl->AccumulatePresentOverlap(feedback.GPUStartTime, feedback.GPUEndTime);
                            }
                        }
                        if (heapObj) {
                            ResolvePresDiagHeap(ps, heapObj, freq, tsSnap);
                            ps->presTsBusy[presSlot].store(false, std::memory_order_release);
                        }
                    }
                    if (fbGroup) dispatch_group_leave(fbGroup);
                }];

                const uint64_t wait3dVal = pkt.wait3dReadyVal;
                const int32_t sig3dSlot = pkt.signal3dSlot;
                pkt.wait3dReadyVal = 0;
                pkt.signal3dSlot = -1;
                {
                    std::lock_guard<std::mutex> clk(commitMutex_);
                    CommitResidencyIfNeeded();
                    if (wait3dVal > 0 && gpu3dReadyEvent_ && gpu3dReadyEvent_.signaledValue < wait3dVal) {
                        [q4 waitForEvent:gpu3dReadyEvent_ value:wait3dVal];
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q4 commit:cbs count:1 options:opts];
                    if (sig3dSlot >= 0 && uint32_t(sig3dSlot) < k3DSlots && gpu3dConsumedEvent_[sig3dSlot]) {
                        const uint64_t cv = gpu3dConsumedSeq_[sig3dSlot].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                        [q4 signalEvent:gpu3dConsumedEvent_[sig3dSlot] value:cv];
                    }
                }
                return;
            }
        }
#endif
        if (pkt.m3CmdBuf) {
            id<MTLCommandBuffer> cb = pkt.m3CmdBuf;
            pkt.m3CmdBuf = nil;
            const int32_t sig3dSlot = pkt.signal3dSlot;
            pkt.wait3dReadyVal = 0;
            pkt.signal3dSlot = -1;
            if (fbGroup) dispatch_group_enter(fbGroup);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
                if (ps) {
                    const CFTimeInterval dt = doneCb.GPUEndTime - doneCb.GPUStartTime;
                    if (dt > 0.0 && dt < 1.0) {
                        const uint64_t ns = uint64_t(dt * 1e9);
                        const uint64_t totalNs =
                            ps->frameGpuNs[bucket].fetch_add(ns, std::memory_order_relaxed) + ns;
                        ps->lastGpuMs.store(double(totalNs) * 1e-6, std::memory_order_relaxed);
                    }
                }
                if (fbGroup) dispatch_group_leave(fbGroup);
            }];
            if (sig3dSlot >= 0 && uint32_t(sig3dSlot) < k3DSlots && gpu3dConsumedEvent_[sig3dSlot]) {
                const uint64_t cv = gpu3dConsumedSeq_[sig3dSlot].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                [cb encodeSignalEvent:gpu3dConsumedEvent_[sig3dSlot] value:cv];
            }
            [cb commit];
        }
    }

    // Split-CB Step 2/3: open lightweight presentation sub-CB for Mid (drawable 1) or Native (drawable 2).
    PresentSubPacket BeginPresentSubPacket(const FramePacket& pkt,
                                           bool isSecondDrawable,
                                           NSString* label = @"DesmumeMetal.PresentSub") {
        PresentSubPacket sub{};
        const uint32_t slot = pkt.slotIndex;
#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && slot < kFrameSlots) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandAllocator> alloc = isSecondDrawable ? m4NatAlloc_[slot] : m4MidAlloc_[slot];
                id<MTL4CommandBuffer> cb = isSecondDrawable ? m4NatCb_[slot] : m4MidCb_[slot];
                id<MTL4ArgumentTable> tv = isSecondDrawable ? m4NatArgV_[slot] : m4MidArgV_[slot];
                id<MTL4ArgumentTable> tf = isSecondDrawable ? m4NatArgF_[slot] : m4MidArgF_[slot];
                if (alloc && cb && tv && tf) {
                    [alloc reset];
                    [cb beginCommandBufferWithAllocator:alloc];
                    if (label) cb.label = label;
                    if (residencySet_) {
                        [cb useResidencySet:residencySet_];
                    }
                    sub.useMetal4 = true;
                    sub.m4CmdBuf = cb;
                    sub.m4ArgTableV = tv;
                    sub.m4ArgTableF = tf;
                    return sub;
                }
            }
        }
#endif
        (void)isSecondDrawable;
        sub.useMetal4 = false;
        sub.m3CmdBuf = [queue3_ commandBuffer];
        if (sub.m3CmdBuf && label) sub.m3CmdBuf.label = label;
        return sub;
    }

    // Split-CB Step 2/3 commit: waits ONLY on this single drawable, presents immediately or with
    // hardware-relative pacing (presentAfterMinimumDuration:), and signals timelineEvent_ on the
    // final sub-CB of the frame.
    void CommitPresentSubPacket(const FramePacket& pkt,
                                PresentSubPacket& sub,
                                id<CAMetalDrawable> drawable,
                                double presentAfterMinDuration,
                                bool isFinalForPacket) {
        (void)presentAfterMinDuration;
        if (isFinalForPacket) {
            slotFence_[pkt.slotIndex] = pkt.timelineValue;
        }
        std::shared_ptr<PresentState> ps = presentState_;
        dispatch_group_t fbGroup = feedbackGroup_;
        const uint32_t bucket = uint32_t(pkt.timelineValue & 15u);
        const bool hasDrawable = (drawable != nil);
#if DM_HAS_METAL4_SDK
        if (sub.useMetal4 && sub.m4CmdBuf && queue4_) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandBuffer> cb = sub.m4CmdBuf;
                id<MTL4CommandQueue> q4 = queue4_;
                sub.m4CmdBuf = nil;
                [cb endCommandBuffer];

                if (fbGroup) dispatch_group_enter(fbGroup);
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                    if (ps) {
                        if (feedback.error != nil) {
                            ps->faulted.store(true, std::memory_order_release);
                        }
                        // Only accumulate timing when no drawable wait poisoned GPUEndTime-GPUStartTime
                        if (!hasDrawable) {
                            const CFTimeInterval dt = feedback.GPUEndTime - feedback.GPUStartTime;
                            if (dt > 0.0 && dt < 1.0) {
                                const uint64_t ns = uint64_t(dt * 1e9);
                                const uint64_t totalNs =
                                    ps->frameGpuNs[bucket].fetch_add(ns, std::memory_order_relaxed) + ns;
                                ps->lastComposeGpuMs.store(0.0, std::memory_order_relaxed);
                                ps->lastGpuMs.store(double(totalNs) * 1e-6, std::memory_order_relaxed);
                            }
                        }
                    }
                    if (fbGroup) dispatch_group_leave(fbGroup);
                }];

                {
                    std::lock_guard<std::mutex> clk(commitMutex_);
                    CommitResidencyIfNeeded();
                    if (drawable) {
                        [q4 waitForDrawable:drawable];
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q4 commit:cbs count:1 options:opts];
                    if (drawable) {
                        [q4 signalDrawable:drawable];
                    }
                    if (isFinalForPacket && timelineEvent_) {
                        [q4 signalEvent:timelineEvent_ value:pkt.timelineValue];
                    }
                }
                if (drawable) {
#if !TARGET_OS_SIMULATOR
                    if (presentAfterMinDuration > 0.0) {
                        [drawable presentAfterMinimumDuration:presentAfterMinDuration];
                    } else
#endif
                    {
                        [drawable present];
                    }
                }
                return;
            }
        }
#endif
        if (sub.m3CmdBuf) {
            id<MTLCommandBuffer> cb = sub.m3CmdBuf;
            sub.m3CmdBuf = nil;
            if (fbGroup) dispatch_group_enter(fbGroup);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
                if (ps && !hasDrawable) {
                    const CFTimeInterval dt = doneCb.GPUEndTime - doneCb.GPUStartTime;
                    if (dt > 0.0 && dt < 1.0) {
                        const uint64_t ns = uint64_t(dt * 1e9);
                        const uint64_t totalNs =
                            ps->frameGpuNs[bucket].fetch_add(ns, std::memory_order_relaxed) + ns;
                        ps->lastGpuMs.store(double(totalNs) * 1e-6, std::memory_order_relaxed);
                    }
                }
                if (fbGroup) dispatch_group_leave(fbGroup);
            }];
            if (drawable) {
#if !TARGET_OS_SIMULATOR
                if (presentAfterMinDuration > 0.0) {
                    [cb presentDrawable:drawable afterMinimumDuration:presentAfterMinDuration];
                } else
#endif
                {
                    [cb presentDrawable:drawable];
                }
            }
            if (isFinalForPacket && timelineEvent_) {
                [cb encodeSignalEvent:timelineEvent_ value:pkt.timelineValue];
            }
            [cb commit];
        } else if (isFinalForPacket) {
            FinalizeSplitPacketNoDrawable(pkt);
        }
    }

    // Signals timelineEvent_ when a split-CB packet had no drawable to present in its final step.
    void FinalizeSplitPacketNoDrawable(const FramePacket& pkt) {
        slotFence_[pkt.slotIndex] = pkt.timelineValue;
        if (!timelineEvent_) return;
#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && queue4_) {
            if (@available(iOS 26.0, *)) {
                std::lock_guard<std::mutex> clk(commitMutex_);
                [static_cast<id<MTL4CommandQueue>>(queue4_) signalEvent:timelineEvent_ value:pkt.timelineValue];
                return;
            }
        }
#endif
        if (queue3_) {
            id<MTLCommandBuffer> cb = [queue3_ commandBuffer];
            if (cb) {
                [cb encodeSignalEvent:timelineEvent_ value:pkt.timelineValue];
                [cb commit];
            }
        }
    }

    void CommitFrame(FramePacket& pkt,
                     id<CAMetalDrawable> drawable = nil,
                     bool waitForCompletion = false,
                     id<CAMetalDrawable> secondDrawable = nil,
                     double secondPresentAtTime = 0.0) {
        slotFence_[pkt.slotIndex] = pkt.timelineValue;
        std::shared_ptr<PresentState> ps = presentState_;
        dispatch_group_t fbGroup = feedbackGroup_;

#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && pkt.m4CmdBuf && queue4_) {
            if (@available(iOS 26.0, *)) {
                id<MTL4CommandBuffer> cb = pkt.m4CmdBuf;
                id<MTL4CommandQueue> q4 = queue4_;
                pkt.m4CmdBuf = nil;
                [cb endCommandBuffer];

                if (fbGroup) dispatch_group_enter(fbGroup);
                std::shared_ptr<OverlapTracker> ovl = overlapTracker_;
                const uint32_t presSlot = pkt.slotIndex;
                const DiagSpanList tsSnap = (presSlot < kFrameSlots) ? slotPresSpans_[presSlot] : DiagSpanList{};
                if (presSlot < kFrameSlots) slotPresSpans_[presSlot] = DiagSpanList{};
                id heapObj = (presSlot < kFrameSlots && tsSnap.active && tsSnap.count > 0) ? tsHeapPres_[presSlot] : nil;
                const uint64_t freq = tsFreq_;
                if (heapObj && ps) {
                    ps->presTsBusy[presSlot].store(true, std::memory_order_release);
                }
                MTL4CommitOptions* opts = [MTL4CommitOptions new];
                [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                    if (ps) {
                        if (feedback.error != nil) {
                            ps->faulted.store(true, std::memory_order_release);
                        }
                        const CFTimeInterval dt = feedback.GPUEndTime - feedback.GPUStartTime;
                        if (dt > 0.0 && dt < 1.0) {
                            const uint64_t ns = uint64_t(dt * 1e9);
                            ps->lastGpuMs.store(dt * 1000.0, std::memory_order_relaxed);
                            ps->q4SumNs.fetch_add(ns, std::memory_order_relaxed);
                            ps->q4Count.fetch_add(1u, std::memory_order_relaxed);
                            UpdateMaxAtomic(ps->q4MaxNs, ns);
                            if (ovl) {
                                ovl->AccumulatePresentOverlap(feedback.GPUStartTime, feedback.GPUEndTime);
                            }
                        }
                        if (heapObj) {
                            ResolvePresDiagHeap(ps, heapObj, freq, tsSnap);
                            ps->presTsBusy[presSlot].store(false, std::memory_order_release);
                        }
                    }
                    if (fbGroup) dispatch_group_leave(fbGroup);
                }];

                const uint64_t wait3dVal = pkt.wait3dReadyVal;
                const int32_t sig3dSlot = pkt.signal3dSlot;
                pkt.wait3dReadyVal = 0;
                pkt.signal3dSlot = -1;
                {
                    std::lock_guard<std::mutex> clk(commitMutex_);
                    CommitResidencyIfNeeded();
                    if (wait3dVal > 0 && gpu3dReadyEvent_ && gpu3dReadyEvent_.signaledValue < wait3dVal) {
                        [q4 waitForEvent:gpu3dReadyEvent_ value:wait3dVal];
                    }
                    if (drawable) {
                        [q4 waitForDrawable:drawable];
                    }
                    if (secondDrawable) {
                        [q4 waitForDrawable:secondDrawable];
                    }
                    id<MTL4CommandBuffer> cbs[1] = { cb };
                    [q4 commit:cbs count:1 options:opts];
                    if (sig3dSlot >= 0 && uint32_t(sig3dSlot) < k3DSlots && gpu3dConsumedEvent_[sig3dSlot]) {
                        const uint64_t cv = gpu3dConsumedSeq_[sig3dSlot].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                        [q4 signalEvent:gpu3dConsumedEvent_[sig3dSlot] value:cv];
                    }
                    if (drawable) {
                        [q4 signalDrawable:drawable];
                    }
                    if (secondDrawable) {
                        [q4 signalDrawable:secondDrawable];
                    }
                    if (timelineEvent_) {
                        [q4 signalEvent:timelineEvent_ value:pkt.timelineValue];
                    }
                }
                if (drawable) {
                    [drawable present];
                }
                if (secondDrawable) {
                    if (secondPresentAtTime > 0.0) {
                        [secondDrawable presentAtTime:secondPresentAtTime];
                    } else {
                        [secondDrawable present];
                    }
                }
                if (waitForCompletion && timelineEvent_) {
                    const uint64_t startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                    while (timelineEvent_.signaledValue < pkt.timelineValue) {
                        if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startNs) > 500000000ull) {
                            break;
                        }
                        struct timespec ts{0, 150000};
                        nanosleep(&ts, nullptr);
                    }
                }
                return;
            }
        }
#endif
        if (pkt.m3CmdBuf) {
            id<MTLCommandBuffer> cb = pkt.m3CmdBuf;
            pkt.m3CmdBuf = nil;
            if (fbGroup) dispatch_group_enter(fbGroup);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
                if (ps) {
                    const CFTimeInterval dt = doneCb.GPUEndTime - doneCb.GPUStartTime;
                    if (dt > 0.0 && dt < 1.0) {
                        ps->lastGpuMs.store(dt * 1000.0, std::memory_order_relaxed);
                    }
                }
                if (fbGroup) dispatch_group_leave(fbGroup);
            }];
            if (drawable) {
                [cb presentDrawable:drawable];
            }
            if (secondDrawable) {
                if (secondPresentAtTime > 0.0) {
                    [cb presentDrawable:secondDrawable atTime:secondPresentAtTime];
                } else {
                    [cb presentDrawable:secondDrawable];
                }
            }
            if (pkt.signal3dSlot >= 0 && uint32_t(pkt.signal3dSlot) < k3DSlots &&
                gpu3dConsumedEvent_[pkt.signal3dSlot]) {
                const uint64_t cv = gpu3dConsumedSeq_[pkt.signal3dSlot].fetch_add(1u, std::memory_order_acq_rel) + 1u;
                [cb encodeSignalEvent:gpu3dConsumedEvent_[pkt.signal3dSlot] value:cv];
            }
            pkt.wait3dReadyVal = 0;
            pkt.signal3dSlot = -1;
            if (timelineEvent_) {
                [cb encodeSignalEvent:timelineEvent_ value:pkt.timelineValue];
            }
            [cb commit];
            if (waitForCompletion) {
                [cb waitUntilCompleted];
            }
        }
    }

    // Helper: create render/compute PSOs with write-through MTLBinaryArchive caching
    // (works transparently with Metal 4 or Metal 3).
    id<MTLRenderPipelineState> NewRenderPSO(MTLRenderPipelineDescriptor* desc,
                                            id<MTLBinaryArchive> archive = nil,
                                            NSError** outErr = nil) {
        if (!device_ || !desc) return nil;
        if (archive) {
            std::lock_guard<std::mutex> alk(archiveMutex_);
            desc.binaryArchives = @[ archive ];
            NSError* missErr = nil;
            id<MTLRenderPipelineState> pso =
                [device_ newRenderPipelineStateWithDescriptor:desc
                                                      options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                   reflection:nil
                                                        error:&missErr];
            if (pso) {
                return pso;
            }
            NSError* addErr = nil;
            if ([archive addRenderPipelineFunctionsWithDescriptor:desc error:&addErr]) {
                archiveDirty_.store(true, std::memory_order_relaxed);
            } else {
                desc.binaryArchives = nil;
            }
            return [device_ newRenderPipelineStateWithDescriptor:desc error:outErr];
        }
        return [device_ newRenderPipelineStateWithDescriptor:desc error:outErr];
    }

    id<MTLComputePipelineState> NewComputePSO(id<MTLFunction> fn,
                                              id<MTLBinaryArchive> archive = nil,
                                              NSError** outErr = nil) {
        if (!device_ || !fn) return nil;
        if (archive) {
            std::lock_guard<std::mutex> alk(archiveMutex_);
            MTLComputePipelineDescriptor* desc = [MTLComputePipelineDescriptor new];
            desc.computeFunction = fn;
            desc.binaryArchives = @[ archive ];
            NSError* missErr = nil;
            id<MTLComputePipelineState> pso =
                [device_ newComputePipelineStateWithDescriptor:desc
                                                       options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                    reflection:nil
                                                         error:&missErr];
            if (pso) {
                return pso;
            }
            NSError* addErr = nil;
            if ([archive addComputePipelineFunctionsWithDescriptor:desc error:&addErr]) {
                archiveDirty_.store(true, std::memory_order_relaxed);
                return [device_ newComputePipelineStateWithDescriptor:desc
                                                              options:MTLPipelineOptionNone
                                                           reflection:nil
                                                                error:outErr];
            }
            return [device_ newComputePipelineStateWithFunction:fn error:outErr];
        }
        return [device_ newComputePipelineStateWithFunction:fn error:outErr];
    }

    bool IsArchiveDirty() const {
        return archiveDirty_.load(std::memory_order_relaxed);
    }

    bool SaveBinaryArchive(id<MTLBinaryArchive> archive, const std::string& path, bool force = false) {
        if (!archive || path.empty()) return false;
        std::lock_guard<std::mutex> alk(archiveMutex_);
        if (!force && !archiveDirty_.load(std::memory_order_relaxed)) {
            return true;
        }
        const std::string tmpPath = path + ".tmp";
        NSURL* tmpUrl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmpPath.c_str()]];
        NSError* err = nil;
        if (![archive serializeToURL:tmpUrl error:&err]) {
            std::remove(tmpPath.c_str());
            return false;
        }
        if (std::rename(tmpPath.c_str(), path.c_str()) != 0) {
            std::remove(tmpPath.c_str());
            return false;
        }
        archiveDirty_.store(false, std::memory_order_relaxed);
        return true;
    }

private:
    struct RetiredItem {
        uint64_t retireAfter = 0;
        id object = nil;
    };

    static void UpdateMaxAtomic(std::atomic<uint64_t>& dst, uint64_t val) {
        uint64_t cur = dst.load(std::memory_order_relaxed);
        while (val > cur && !dst.compare_exchange_weak(cur, val, std::memory_order_relaxed)) {}
    }

    static constexpr uint32_t kMaxDiagSpans = 8u;
    static constexpr uint32_t kMaxDiagTsEntries = kMaxDiagSpans * 2u;

    struct DiagSpan {
        uint8_t stage = 0;
        uint16_t startIdx = 0;
        uint16_t endIdx = 0;
    };

    struct DiagSpanList {
        DiagSpan spans[kMaxDiagSpans]{};
        uint32_t count = 0;
        uint16_t tsUsed = 0;
        bool active = false;
    };

    struct OverlapTracker {
        static constexpr size_t kHist = 8;
        std::mutex mtx;
        double start3d[kHist] = {};
        double end3d[kHist] = {};
        size_t cursor = 0;
        size_t count = 0;
        std::atomic<uint64_t> overlapSumNs{0};
        std::atomic<uint64_t> overlapCount{0};

        void Record3D(double s, double e) {
            if (!(e > s)) return;
            std::lock_guard<std::mutex> lk(mtx);
            start3d[cursor] = s;
            end3d[cursor] = e;
            cursor = (cursor + 1u) % kHist;
            if (count < kHist) count++;
        }

        void AccumulatePresentOverlap(double ps, double pe) {
            if (!(pe > ps)) return;
            std::pair<double, double> segs[kHist];
            size_t n = 0;
            {
                std::lock_guard<std::mutex> lk(mtx);
                for (size_t i = 0; i < count; ++i) {
                    const double a = std::max(ps, start3d[i]);
                    const double b = std::min(pe, end3d[i]);
                    if (b > a) {
                        segs[n++] = {a, b};
                    }
                }
            }
            double ovlS = 0.0;
            if (n > 0) {
                std::sort(segs, segs + n);
                double curA = segs[0].first;
                double curB = segs[0].second;
                for (size_t i = 1; i < n; ++i) {
                    if (segs[i].first <= curB) {
                        curB = std::max(curB, segs[i].second);
                    } else {
                        ovlS += (curB - curA);
                        curA = segs[i].first;
                        curB = segs[i].second;
                    }
                }
                ovlS += (curB - curA);
            }
            overlapSumNs.fetch_add(uint64_t(ovlS * 1e9), std::memory_order_relaxed);
            overlapCount.fetch_add(1u, std::memory_order_relaxed);
        }
    };

    struct State3D {
        std::mutex mtx;
        std::condition_variable cv;
        uint64_t doneSeq = 0;
        std::atomic<uint64_t> doneSeqAtomic{0};
        std::atomic<double> lastGpuMs{0.0};
        std::atomic<bool> faulted{false};
        std::atomic<uint64_t> cbSumNs{0};
        std::atomic<uint64_t> cbCount{0};
        std::atomic<uint64_t> cbMaxNs{0};
        std::atomic<uint64_t> stageNs[size_t(Gpu3DPassStage::Count)]{};
        std::atomic<uint64_t> tsFrames{0};
    };

    struct PresentState {
        std::atomic<uint64_t> frameGpuNs[16]{};
        std::atomic<bool> faulted{false};
        std::atomic<double> lastGpuMs{0.0};
        std::atomic<double> lastComposeGpuMs{0.0};
        std::atomic<uint64_t> q4SumNs{0};
        std::atomic<uint64_t> q4Count{0};
        std::atomic<uint64_t> q4MaxNs{0};
        std::atomic<uint64_t> stageNs[size_t(GpuPresPassStage::Count)]{};
        std::atomic<uint64_t> tsFrames{0};
        std::atomic<bool> presTsBusy[kFrameSlots]{};
    };

    static void ResolvePresDiagHeap(const std::shared_ptr<PresentState>& ps,
                                    id heapObj,
                                    uint64_t freq,
                                    const DiagSpanList& tsSnap) {
#if DM_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (!ps || !heapObj || freq == 0 || tsSnap.tsUsed == 0 || tsSnap.count == 0) return;
            @autoreleasepool {
                NSData* data = [static_cast<id<MTL4CounterHeap>>(heapObj)
                    resolveCounterRange:NSMakeRange(0, tsSnap.tsUsed)];
                if (data && data.length >= size_t(tsSnap.tsUsed) * sizeof(MTL4TimestampHeapEntry)) {
                    const auto* entries =
                        reinterpret_cast<const MTL4TimestampHeapEntry*>(data.bytes);
                    const double ticksToNs = 1e9 / double(freq);
                    bool anyValid = false;
                    uint64_t composeNs = 0;
                    for (uint32_t i = 0; i < tsSnap.count; ++i) {
                        const auto& sp = tsSnap.spans[i];
                        if (sp.startIdx < tsSnap.tsUsed && sp.endIdx < tsSnap.tsUsed &&
                            sp.stage < uint8_t(GpuPresPassStage::Count)) {
                            const uint64_t t0 = entries[sp.startIdx].timestamp;
                            const uint64_t t1 = entries[sp.endIdx].timestamp;
                            if (t0 != 0 && t1 > t0) {
                                const uint64_t spanNs = uint64_t(double(t1 - t0) * ticksToNs);
                                ps->stageNs[sp.stage].fetch_add(spanNs, std::memory_order_relaxed);
                                if (sp.stage == uint8_t(GpuPresPassStage::Compose)) {
                                    composeNs += spanNs;
                                }
                                anyValid = true;
                            }
                        }
                    }
                    if (composeNs > 0) {
                        const double curMs = double(composeNs) * 1e-6;
                        if (curMs > 0.01 && curMs < 200.0) {
                            const double prev = ps->lastComposeGpuMs.load(std::memory_order_relaxed);
                            const double next = (prev > 0.01) ? (prev * 0.75 + curMs * 0.25) : curMs;
                            ps->lastComposeGpuMs.store(next, std::memory_order_relaxed);
                        }
                    }
                    if (anyValid) {
                        ps->tsFrames.fetch_add(1u, std::memory_order_relaxed);
                    }
                }
            }
        }
#else
        (void)ps; (void)heapObj; (void)freq; (void)tsSnap;
#endif
    }

    id tsHeap3D_[k3DSlots] = {nil, nil};
    id tsHeapPres_[kFrameSlots] = {nil, nil, nil, nil};
    uint64_t tsFreq_ = 0;
    DiagSpanList slot3DSpans_[k3DSlots]{};
    DiagSpanList slotPresSpans_[kFrameSlots]{};
    std::shared_ptr<OverlapTracker> overlapTracker_;

    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> queue3_ = nil;
    id<MTLCommandQueue> queue3D3_ = nil;
    id queue4_ = nil;        // id<MTL4CommandQueue> (Offscreen Compose / FI)
    id queue3D4_ = nil;      // id<MTL4CommandQueue> (Dedicated offscreen 3D)
    id presentQueue4_ = nil; // id<MTL4CommandQueue> (Dedicated 120 Hz CADisplayLink Present)
    id compiler4_ = nil;     // id<MTL4Compiler>
    id residencySet_ = nil;  // id<MTLResidencySet>

    id asyncPresAlloc_[kFrameSlots] = {nil, nil, nil, nil};
    id asyncPresCb_[kFrameSlots] = {nil, nil, nil, nil};
    id asyncPresArgV_[kFrameSlots] = {nil, nil, nil, nil};
    id asyncPresArgF_[kFrameSlots] = {nil, nil, nil, nil};
    id<MTLBuffer> asyncPresRectBuf_[kFrameSlots] = {nil, nil, nil, nil};
    dispatch_semaphore_t asyncPresSem_[kFrameSlots] = {nil, nil, nil, nil};
    id asyncPresIdleAlloc_ = nil;
    id asyncPresIdleCb_ = nil;
    dispatch_semaphore_t asyncPresIdleSem_ = nil;
    uint32_t asyncPresSlotCursor_ = 0;
    std::atomic<bool> asyncPresentHasInFlight_{false};
    std::mutex asyncIdleMutex_;
    id<MTLSharedEvent> fiReadyEvent_ = nil;
    std::atomic<uint64_t> fiReadySeq_{0};
    uint64_t lastWaitedFiReadyVal_ = 0;
    id<MTLSharedEvent> fiConsumedEvent_[kFiSnapSlots] = {nil, nil, nil, nil};
    std::atomic<uint64_t> fiConsumedSeq_[kFiSnapSlots]{};
    std::mutex commitMutex_;

    id<MTLSharedEvent> gpu3dReadyEvent_ = nil;
    std::atomic<uint64_t> gpu3dReadySeq_{0};
    id<MTLSharedEvent> gpu3dConsumedEvent_[k3DSlots] = {nil, nil};
    std::atomic<uint64_t> gpu3dConsumedSeq_[k3DSlots]{};

    id m4Alloc3D_[k3DSlots] = {nil, nil};
    id m4CmdBuf3D_[k3DSlots] = {nil, nil};
    id m4ArgV3D_[k3DSlots] = {nil, nil};
    id m4ArgF3D_[k3DSlots] = {nil, nil};
    id m4ArgC3D_[k3DSlots] = {nil, nil};
    id<MTLBuffer> uniform3D_[k3DSlots] = {nil, nil};
    uint8_t* uniform3DPtr_[k3DSlots] = {nullptr, nullptr};
    uint64_t uniform3DGpu_[k3DSlots] = {0, 0};
    size_t uniform3DCursor_[k3DSlots] = {0, 0};
    uint64_t slot3DSeq_[k3DSlots] = {0, 0};
    uint64_t nextSeq3D_ = 0;
    std::shared_ptr<State3D> state3D_;

    id m4Alloc_[kFrameSlots] = {nil, nil, nil, nil};
    id m4CmdBuf_[kFrameSlots] = {nil, nil, nil, nil};
    id m4ArgV_[kFrameSlots] = {nil, nil, nil, nil};
    id m4ArgF_[kFrameSlots] = {nil, nil, nil, nil};
    id m4ArgC_[kFrameSlots] = {nil, nil, nil, nil};
    id m4MidAlloc_[kFrameSlots] = {nil, nil, nil, nil};
    id m4MidCb_[kFrameSlots] = {nil, nil, nil, nil};
    id m4MidArgV_[kFrameSlots] = {nil, nil, nil, nil};
    id m4MidArgF_[kFrameSlots] = {nil, nil, nil, nil};
    id m4NatAlloc_[kFrameSlots] = {nil, nil, nil, nil};
    id m4NatCb_[kFrameSlots] = {nil, nil, nil, nil};
    id m4NatArgV_[kFrameSlots] = {nil, nil, nil, nil};
    id m4NatArgF_[kFrameSlots] = {nil, nil, nil, nil};

    id<MTLBuffer> uniformRing_ = nil;
    uint8_t* uniformBasePtr_ = nullptr;
    uint64_t uniformBaseGpu_ = 0;
    size_t uniformCursor_[kFrameSlots] = {0, 0, 0, 0};

    id<MTLSharedEvent> timelineEvent_ = nil;
    std::atomic<uint64_t> timelineSeq_{0};
    uint64_t slotFence_[kFrameSlots] = {0, 0, 0, 0};
    uint32_t nextSlot_ = 0;
    dispatch_group_t feedbackGroup_ = nil;
    std::shared_ptr<PresentState> presentState_;

    std::mutex resMutex_;
    bool residencyDirty_ = false;
    std::vector<RetiredItem> retired_;
    std::vector<id> attachedLayerSets_;

    std::mutex archiveMutex_;
    std::atomic<bool> archiveDirty_{false};

    bool useMetal4_ = false;
    std::atomic<bool> shutDown_{false};
};

} // namespace DesmumeMetal

#endif // DESMUME_METAL_MTL4_CONTEXT_H
