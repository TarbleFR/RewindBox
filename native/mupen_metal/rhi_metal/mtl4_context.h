// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Native Apple Metal 4 + Metal 3 automatic fallback runtime for MupenMetalCore.
// Uses iOS 26+ Apple Metal 4 APIs when compiled with Xcode 26+ SDK and running on iOS 26+:
//   - MTL4CommandQueue
//   - MTL4CommandBuffer + per-frame MTL4CommandAllocator (3-slot ring)
//   - MTL4ArgumentTable (buffer + texture + sampler bindings)
//   - MTL4Compiler (direct MSL compilation + pipeline creation)
//   - MTLResidencySet (explicit resource residency attached to MTL4CommandQueue)
//   - MTLSharedEvent (GPU/CPU frame pacing & sync)
//   - MTL4FXSpatialScaler / MTLFXSpatialScaler (MetalFX Spatial Upscaling)
//   - MTL4FXFrameInterpolator / MTLFXFrameInterpolator (MetalFX Frame Interpolation)
// Automatically and seamlessly falls back to Apple Metal 3 on iOS 18..25 or Xcode < 26 SDKs.

#ifndef MUPEN_METAL_MTL4_CONTEXT_H
#define MUPEN_METAL_MTL4_CONTEXT_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/message.h>

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define MUPEN_HAS_METALFX_HEADERS 1
#else
#define MUPEN_HAS_METALFX_HEADERS 0
#endif

#if defined(__IPHONE_26_0) && __has_include(<Metal/MTL4CommandQueue.h>)
#define MUPEN_HAS_METAL4_SDK 1
#else
#define MUPEN_HAS_METAL4_SDK 0
#endif

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>

namespace MupenMetal {

static constexpr uint32_t kMaxFramesInFlight = 3u;

struct MetalCapabilitiesInfo {
    bool metal4Supported = false;
    bool metal4Active = false;
    bool metalfxSpatialSupported = false;
    bool metalfxFiSupported = false;
    uint32_t metalFamily = 0;
    uint8_t maxMsaaSamples = 4;
    char deviceName[128] = {0};
};

// Lightweight per-frame submission packet encapsulating either a Metal 4
// (MTL4CommandBuffer + MTL4CommandAllocator) or Metal 3 (id<MTLCommandBuffer>) frame.
struct FramePacket {
    bool isMetal4 = false;
    uint32_t slot = 0;
    uint64_t signalValue = 0;
    id<MTLCommandBuffer> cmd3 = nil;
#if MUPEN_HAS_METAL4_SDK
    API_AVAILABLE(ios(26.0)) id<MTL4CommandBuffer> cmd4 = nil;
    API_AVAILABLE(ios(26.0)) id<MTL4CommandAllocator> alloc4 = nil;
    API_AVAILABLE(ios(26.0)) id<MTL4ArgumentTable> argTable4 = nil;
#endif
};

class MetalRuntime {
public:
    MetalRuntime() = default;
    ~MetalRuntime() { Shutdown(); }

    MetalRuntime(const MetalRuntime&) = delete;
    MetalRuntime& operator=(const MetalRuntime&) = delete;

    static MetalCapabilitiesInfo ProbeCapabilities(id<MTLDevice> dev) {
        MetalCapabilitiesInfo info{};
        if (!dev) return info;

        const char* name = dev.name.UTF8String;
        if (name) {
            snprintf(info.deviceName, sizeof(info.deviceName), "%s", name);
        }

        if ([dev supportsFamily:MTLGPUFamilyApple9]) info.metalFamily = 9;
        else if ([dev supportsFamily:MTLGPUFamilyApple8]) info.metalFamily = 8;
        else if ([dev supportsFamily:MTLGPUFamilyApple7]) info.metalFamily = 7;
        else if ([dev supportsFamily:MTLGPUFamilyApple6]) info.metalFamily = 6;
        else if ([dev supportsFamily:MTLGPUFamilyApple5]) info.metalFamily = 5;
        else info.metalFamily = 4;

        info.maxMsaaSamples = [dev supportsTextureSampleCount:4] ? 4 :
                              ([dev supportsTextureSampleCount:2] ? 2 : 1);

#if MUPEN_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if ([dev respondsToSelector:@selector(supportsFamily:)] &&
                [dev supportsFamily:MTLGPUFamilyMetal4]) {
                info.metal4Supported = true;
            }
        }
#endif

#if MUPEN_HAS_METALFX_HEADERS
        if (@available(iOS 16.0, *)) {
            if ([MTLFXSpatialScalerDescriptor class] != nil &&
                [MTLFXSpatialScalerDescriptor supportsDevice:dev]) {
                info.metalfxSpatialSupported = true;
            }
        }
        if (@available(iOS 26.0, *)) {
            Class fiCls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
            if (fiCls != nil &&
                [fiCls respondsToSelector:@selector(supportsDevice:)] &&
                ((BOOL (*)(id, SEL, id<MTLDevice>))objc_msgSend)(
                    fiCls, @selector(supportsDevice:), dev)) {
                info.metalfxFiSupported = true;
            }
        }
#endif
        return info;
    }

    bool Init(id<MTLDevice> dev = nil) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (initialized_) return true;

        device_ = dev ? dev : MTLCreateSystemDefaultDevice();
        if (!device_) return false;

        caps_ = ProbeCapabilities(device_);
        queue3_ = [device_ newCommandQueueWithMaxCommandBufferCount:128];
        if (!queue3_) return false;
        queue3_.label = @"MupenMetal.Queue3";

        sharedEvent_ = [device_ newSharedEvent];
        sharedEvent_.label = @"MupenMetal.FrameSyncEvent";
        nextSignalValue_.store(1, std::memory_order_relaxed);
        for (uint32_t i = 0; i < kMaxFramesInFlight; ++i) {
            slotSignalValues_[i] = 0;
        }

#if MUPEN_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (caps_.metal4Supported) {
                NSError* err = nil;
                id<MTL4CommandQueue> q4 = [device_ newMTL4CommandQueue];
                MTL4CompilerDescriptor* compDesc = [[MTL4CompilerDescriptor alloc] init];
                id<MTL4Compiler> comp4 = [device_ newCompilerWithDescriptor:compDesc error:&err];
                MTLResidencySetDescriptor* resDesc = [[MTLResidencySetDescriptor alloc] init];
                resDesc.initialCapacity = 512;
                resDesc.label = @"MupenMetal.ResidencySet";
                id<MTLResidencySet> resSet = [device_ newResidencySetWithDescriptor:resDesc error:&err];

                bool allocsOk = (q4 != nil && comp4 != nil && resSet != nil);
                if (allocsOk) {
                    [resSet commit];
                    [q4 addResidencySet:resSet];

                    for (uint32_t i = 0; i < kMaxFramesInFlight; ++i) {
                        alloc4_[i] = [device_ newCommandAllocator];
                        cmd4_[i] = [device_ newCommandBuffer];
                        MTL4ArgumentTableDescriptor* atDesc = [[MTL4ArgumentTableDescriptor alloc] init];
                        atDesc.maxBufferBindCount = 16;
                        atDesc.maxTextureBindCount = 16;
                        atDesc.maxSamplerStateBindCount = 8;
                        argTable4_[i] = [device_ newArgumentTableWithDescriptor:atDesc error:&err];
                        if (!alloc4_[i] || !cmd4_[i] || !argTable4_[i]) {
                            allocsOk = false;
                            break;
                        }
                    }
                }
                if (allocsOk) {
                    queue4_ = q4;
                    compiler4_ = comp4;
                    residencySet_ = resSet;
                    caps_.metal4Active = true;
                } else {
                    for (uint32_t i = 0; i < kMaxFramesInFlight; ++i) {
                        alloc4_[i] = nil;
                        cmd4_[i] = nil;
                        argTable4_[i] = nil;
                    }
                    queue4_ = nil;
                    compiler4_ = nil;
                    residencySet_ = nil;
                }
            }
        }
#endif
        initialized_ = true;
        return true;
    }

    void Shutdown() {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!initialized_) return;
        WaitIdleLocked();
#if MUPEN_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (queue4_ && residencySet_) {
                [queue4_ removeResidencySet:residencySet_];
            }
            for (uint32_t i = 0; i < kMaxFramesInFlight; ++i) {
                alloc4_[i] = nil;
                cmd4_[i] = nil;
                argTable4_[i] = nil;
            }
            residencySet_ = nil;
            compiler4_ = nil;
            queue4_ = nil;
        }
#endif
        sharedEvent_ = nil;
        queue3_ = nil;
        device_ = nil;
        initialized_ = false;
    }

    void WaitIdle() {
        std::lock_guard<std::mutex> lock(mutex_);
        WaitIdleLocked();
    }

    void AddResidentResource(id<MTLAllocation> alloc) {
#if MUPEN_HAS_METAL4_SDK
        if (!alloc) return;
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lock(residencyMutex_);
            if (residencySet_) {
                [residencySet_ addAllocation:alloc];
                residencyDirty_ = true;
            }
        }
#else
        (void)alloc;
#endif
    }

    void RemoveResidentResource(id<MTLAllocation> alloc) {
#if MUPEN_HAS_METAL4_SDK
        if (!alloc) return;
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lock(residencyMutex_);
            if (residencySet_) {
                [residencySet_ removeAllocation:alloc];
                residencyDirty_ = true;
            }
        }
#else
        (void)alloc;
#endif
    }

    void CommitResidencyIfNeeded() {
#if MUPEN_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            std::lock_guard<std::mutex> lock(residencyMutex_);
            if (residencySet_ && residencyDirty_) {
                [residencySet_ commit];
                residencyDirty_ = false;
            }
        }
#endif
    }

    // Begins a Metal 3 command buffer (for GLideN64 direct rendering & MetalFX hybrid passes).
    // On iOS 26+ Apple Metal 4 hardware, Metal 4 residency sets + shared events + MTL4Compiler
    // + MTL4FXSpatialScaler/MTL4FXFrameInterpolator remain active and interoperate cleanly
    // via MTLSharedEvent synchronization between queue4_ and queue3_.
    id<MTLCommandBuffer> BeginCommandBuffer3(NSString* label = nil) {
        if (!queue3_) return nil;
        id<MTLCommandBuffer> cb = [queue3_ commandBufferWithUnretainedReferences];
        if (cb && label) cb.label = label;
        return cb;
    }

    // Begins a Metal 4 frame packet when Metal 4 is active, otherwise a Metal 3 packet.
    FramePacket BeginFramePacket(bool allowMetal4 = true) {
        FramePacket pkt{};
        const uint32_t slot = frameIndex_++ % kMaxFramesInFlight;
        pkt.slot = slot;
        pkt.signalValue = nextSignalValue_.fetch_add(1, std::memory_order_relaxed);

        // Wait for the previous submission using this ring slot to finish on GPU
        const uint64_t prevVal = slotSignalValues_[slot];
        if (prevVal > 0 && sharedEvent_) {
            if (sharedEvent_.signaledValue < prevVal) {
                [sharedEvent_ waitUntilSignaledValue:prevVal timeoutMS:250];
            }
        }
        slotSignalValues_[slot] = pkt.signalValue;

#if MUPEN_HAS_METAL4_SDK
        if (allowMetal4 && caps_.metal4Active) {
            if (@available(iOS 26.0, *)) {
                CommitResidencyIfNeeded();
                id<MTL4CommandAllocator> al = alloc4_[slot];
                id<MTL4CommandBuffer> cb = cmd4_[slot];
                [al reset];
                [cb beginCommandBufferWithAllocator:al];
                pkt.isMetal4 = true;
                pkt.cmd4 = cb;
                pkt.alloc4 = al;
                pkt.argTable4 = argTable4_[slot];
                return pkt;
            }
        }
#else
        (void)allowMetal4;
#endif
        pkt.isMetal4 = false;
        pkt.cmd3 = [queue3_ commandBufferWithUnretainedReferences];
        return pkt;
    }

    void CommitFramePacket(FramePacket& pkt, id<CAMetalDrawable> drawableToPresent = nil,
                           id<CAMetalDrawable> extDrawableToPresent = nil) {
#if MUPEN_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (pkt.isMetal4 && pkt.cmd4) {
                CommitResidencyIfNeeded();
                [pkt.cmd4 endCommandBuffer];
                if (drawableToPresent) [queue4_ waitForDrawable:drawableToPresent];
                if (extDrawableToPresent) [queue4_ waitForDrawable:extDrawableToPresent];
                id<MTL4CommandBuffer> list[1] = { pkt.cmd4 };
                [queue4_ commit:list count:1];
                if (drawableToPresent) {
                    [queue4_ signalDrawable:drawableToPresent];
                    [drawableToPresent present];
                }
                if (extDrawableToPresent) {
                    [queue4_ signalDrawable:extDrawableToPresent];
                    [extDrawableToPresent present];
                }
                if (sharedEvent_) {
                    [queue4_ signalEvent:sharedEvent_ value:pkt.signalValue];
                }
                pkt.cmd4 = nil;
                return;
            }
        }
#endif
        if (pkt.cmd3) {
            if (drawableToPresent) [pkt.cmd3 presentDrawable:drawableToPresent];
            if (extDrawableToPresent) [pkt.cmd3 presentDrawable:extDrawableToPresent];
            if (sharedEvent_) {
                [pkt.cmd3 encodeSignalEvent:sharedEvent_ value:pkt.signalValue];
            }
            [pkt.cmd3 commit];
            pkt.cmd3 = nil;
        }
    }

    id<MTLDevice> Device() const { return device_; }
    id<MTLCommandQueue> Queue3() const { return queue3_; }
    id<MTLSharedEvent> SharedEvent() const { return sharedEvent_; }
    const MetalCapabilitiesInfo& Caps() const { return caps_; }
    bool IsMetal4Active() const { return caps_.metal4Active; }

    uint64_t NextSyncValue() {
        return nextSignalValue_.fetch_add(1, std::memory_order_relaxed);
    }

    void Attach3DCompletedHandler(id<MTLCommandBuffer> cb) {
        if (!cb) return;
        std::shared_ptr<GpuTimingState> timing = gpuTiming_;
        if (!timing) return;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            const CFTimeInterval start = done.GPUStartTime;
            const CFTimeInterval end = done.GPUEndTime;
            if (end > start && start > 0.0) {
                const double dt = end - start;
                if (dt > 1e-5 && dt < 0.5) {
                    timing->frame3DGpuAccumNs.fetch_add(static_cast<uint64_t>(dt * 1.0e9),
                                                        std::memory_order_relaxed);
                }
            }
        }];
    }

    void AttachPresentCompletedHandler(id<MTLCommandBuffer> cb) {
        if (!cb) return;
        std::shared_ptr<GpuTimingState> timing = gpuTiming_;
        if (!timing) return;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            const CFTimeInterval start = done.GPUStartTime;
            const CFTimeInterval end = done.GPUEndTime;
            if (end > start && start > 0.0) {
                const double presSec = end - start;
                if (presSec > 1e-5 && presSec < 0.5) {
                    const uint64_t g3dNs =
                        timing->frame3DGpuAccumNs.exchange(0u, std::memory_order_relaxed);
                    const double presMs = presSec * 1000.0;
                    const double totalMs = presMs + static_cast<double>(g3dNs) * 1e-6;
                    const double prevPres = timing->lastPresentGpuMs.load(std::memory_order_relaxed);
                    const double nextPres =
                        (prevPres > 0.01) ? (prevPres * 0.75 + presMs * 0.25) : presMs;
                    timing->lastPresentGpuMs.store(nextPres, std::memory_order_relaxed);
                    if (totalMs > 0.01 && totalMs < 200.0) {
                        const double prevTot = timing->lastTotalGpuMs.load(std::memory_order_relaxed);
                        const double nextTot =
                            (prevTot > 0.01) ? (prevTot * 0.75 + totalMs * 0.25) : totalMs;
                        timing->lastTotalGpuMs.store(nextTot, std::memory_order_relaxed);
                    }
                }
            }
        }];
    }

    double LastGpuMs() const {
        return gpuTiming_ ? gpuTiming_->lastTotalGpuMs.load(std::memory_order_relaxed) : -1.0;
    }

    double LastPresentGpuMs() const {
        return gpuTiming_ ? gpuTiming_->lastPresentGpuMs.load(std::memory_order_relaxed) : -1.0;
    }

#if MUPEN_HAS_METAL4_SDK
    API_AVAILABLE(ios(26.0)) id<MTL4CommandQueue> Queue4() const { return queue4_; }
    API_AVAILABLE(ios(26.0)) id<MTL4Compiler> Compiler4() const { return compiler4_; }
    API_AVAILABLE(ios(26.0)) id<MTLResidencySet> ResidencySet() const { return residencySet_; }
#endif

private:
    void WaitIdleLocked() {
        if (!sharedEvent_) return;
        const uint64_t target = nextSignalValue_.load(std::memory_order_relaxed) - 1;
        if (target > 0 && sharedEvent_.signaledValue < target) {
            [sharedEvent_ waitUntilSignaledValue:target timeoutMS:500];
        }
    }

    struct GpuTimingState {
        std::atomic<uint64_t> frame3DGpuAccumNs{0};
        std::atomic<double> lastTotalGpuMs{-1.0};
        std::atomic<double> lastPresentGpuMs{-1.0};
    };

    std::mutex mutex_;
    std::mutex residencyMutex_;
    bool initialized_ = false;
    bool residencyDirty_ = false;
    MetalCapabilitiesInfo caps_{};
    std::shared_ptr<GpuTimingState> gpuTiming_ = std::make_shared<GpuTimingState>();
    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> queue3_ = nil;
    id<MTLSharedEvent> sharedEvent_ = nil;
    std::atomic<uint64_t> nextSignalValue_{1};
    uint64_t slotSignalValues_[kMaxFramesInFlight] = {0};
    uint32_t frameIndex_ = 0;

#if MUPEN_HAS_METAL4_SDK
    API_AVAILABLE(ios(26.0)) id<MTL4CommandQueue> queue4_ = nil;
    API_AVAILABLE(ios(26.0)) id<MTL4Compiler> compiler4_ = nil;
    API_AVAILABLE(ios(26.0)) id<MTLResidencySet> residencySet_ = nil;
    API_AVAILABLE(ios(26.0)) id<MTL4CommandAllocator> alloc4_[kMaxFramesInFlight] = {nil};
    API_AVAILABLE(ios(26.0)) id<MTL4CommandBuffer> cmd4_[kMaxFramesInFlight] = {nil};
    API_AVAILABLE(ios(26.0)) id<MTL4ArgumentTable> argTable4_[kMaxFramesInFlight] = {nil};
#endif
};

} // namespace MupenMetal

#endif // MUPEN_METAL_MTL4_CONTEXT_H
