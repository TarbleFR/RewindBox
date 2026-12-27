// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CABase.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalLayer.h>

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define AZAHAR_HAS_METALFX_SDK 1
#else
#define AZAHAR_HAS_METALFX_SDK 0
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>

#include "common/logging/log.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_frame_interpolator.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_live_debug.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

// Dedicated high-QoS CADisplayLink thread driving 120 Hz ProMotion presentation
// (1 single drawable per 8.33 ms VSync on present_queue4, zero EmuThread blocking).
@interface RBAzaharMetalDisplayPacer : NSObject {
    std::atomic<Metal::PresentEnhancer*> _enhancer;
    NSThread* _thread;
    CADisplayLink* _link;
    CFRunLoopRef _runLoop;
    std::mutex _stateMutex;
    std::atomic<bool> _stopRequested;
    std::atomic<uint32_t> _desiredHz;
    std::atomic<bool> _hzDirty;
    dispatch_semaphore_t _startedSem;
    dispatch_semaphore_t _stoppedSem;
    bool _running;
}
- (instancetype)initWithEnhancer:(Metal::PresentEnhancer*)enhancer;
- (void)startWithTargetHz:(uint32_t)targetHz;
- (void)updateTargetHz:(uint32_t)targetHz;
- (void)stop;
@end

@implementation RBAzaharMetalDisplayPacer

- (instancetype)initWithEnhancer:(Metal::PresentEnhancer*)enhancer {
    self = [super init];
    if (self) {
        _enhancer.store(enhancer, std::memory_order_relaxed);
        _runLoop = NULL;
        _stopRequested.store(false, std::memory_order_relaxed);
        _desiredHz.store(120u, std::memory_order_relaxed);
        _hzDirty.store(false, std::memory_order_relaxed);
        _running = false;
    }
    return self;
}

- (void)applyPreferredRateToLink:(CADisplayLink*)link targetHz:(uint32_t)hz {
    if (!link) return;
    if (@available(iOS 15.0, *)) {
        const float rate = (hz >= 100u) ? 120.0f : 60.0f;
        link.preferredFrameRateRange = CAFrameRateRangeMake(rate, rate, rate);
    }
}

- (void)startWithTargetHz:(uint32_t)targetHz {
    const uint32_t norm = (targetHz >= 100u) ? 120u : 60u;
    dispatch_semaphore_t startSem = nil;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (_running) {
            if (_desiredHz.exchange(norm, std::memory_order_acq_rel) != norm) {
                _hzDirty.store(true, std::memory_order_release);
            }
            return;
        }
        _desiredHz.store(norm, std::memory_order_release);
        _stopRequested.store(false, std::memory_order_release);
        _hzDirty.store(false, std::memory_order_release);
        startSem = dispatch_semaphore_create(0);
        _startedSem = startSem;
        _stoppedSem = dispatch_semaphore_create(0);
        _thread = [[NSThread alloc] initWithTarget:self
                                          selector:@selector(pacerThreadMain)
                                            object:nil];
        _thread.qualityOfService = NSQualityOfServiceUserInteractive;
        _thread.name = @"AzaharMetal.ProMotion120Hz";
        _running = true;
        [_thread start];
    }
    if (startSem) {
        dispatch_semaphore_wait(startSem, dispatch_time(DISPATCH_TIME_NOW, 500LL * NSEC_PER_MSEC));
    }
}

- (void)updateTargetHz:(uint32_t)targetHz {
    const uint32_t norm = (targetHz >= 100u) ? 120u : 60u;
    if (_desiredHz.exchange(norm, std::memory_order_acq_rel) != norm) {
        _hzDirty.store(true, std::memory_order_release);
    }
}

- (void)stop {
    dispatch_semaphore_t stopSem = nil;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (!_running) return;
        _stopRequested.store(true, std::memory_order_release);
        if (_runLoop != NULL) {
            CFRunLoopStop(_runLoop);
        }
        stopSem = _stoppedSem;
    }
    if (stopSem) {
        dispatch_semaphore_wait(stopSem, dispatch_time(DISPATCH_TIME_NOW, 1500LL * NSEC_PER_MSEC));
    }
    std::lock_guard<std::mutex> lk(_stateMutex);
    _enhancer.store(nullptr, std::memory_order_release);
    _running = false;
    _thread = nil;
    _startedSem = nil;
    _stoppedSem = nil;
}

- (void)pacerThreadMain {
    @autoreleasepool {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        dispatch_semaphore_t startSem = nil;
        dispatch_semaphore_t stopSem = nil;
        {
            std::lock_guard<std::mutex> lk(_stateMutex);
            _runLoop = rl;
            if (_runLoop) CFRetain(_runLoop);
            startSem = _startedSem;
            stopSem = _stoppedSem;
        }
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLinkTick:)];
        [self applyPreferredRateToLink:_link targetHz:_desiredHz.load(std::memory_order_acquire)];
        [_link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSRunLoopCommonModes];
        if (startSem) {
            dispatch_semaphore_signal(startSem);
        }
        while (!_stopRequested.load(std::memory_order_acquire)) {
            @autoreleasepool {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
            }
        }
        [_link invalidate];
        _link = nil;
        {
            std::lock_guard<std::mutex> lk(_stateMutex);
            if (_runLoop) {
                CFRelease(_runLoop);
                _runLoop = NULL;
            }
        }
        if (stopSem) {
            dispatch_semaphore_signal(stopSem);
        }
    }
}

- (void)onDisplayLinkTick:(CADisplayLink*)link {
    if (_stopRequested.load(std::memory_order_acquire)) return;
    if (_hzDirty.exchange(false, std::memory_order_acq_rel)) {
        [self applyPreferredRateToLink:link targetHz:_desiredHz.load(std::memory_order_acquire)];
    }
    double hz = 0.0;
    const CFTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.002 && dt < 0.1) {
        hz = 1.0 / dt;
    }
    if (Metal::PresentEnhancer* enhancer = _enhancer.load(std::memory_order_acquire)) {
        enhancer->OnAsyncDisplayTick(hz);
    }
}

@end

namespace Metal {

namespace {

struct AzaharFGMatchParams {
    u32 cur_w, cur_h;
    u32 bx, by;
    u32 pred_bx, pred_by;
    u32 pred_stride;
    u32 pad0;
};

static bool IsThermalOrPowerConstrained() {
    NSProcessInfo* info = [NSProcessInfo processInfo];
    if ([info isLowPowerModeEnabled]) {
        return true;
    }
    return [info thermalState] >= NSProcessInfoThermalStateSerious;
}

static id<MTLTexture> MakePrivateTex(const Instance& instance,
                                     MTLPixelFormat fmt,
                                     u32 w,
                                     u32 h,
                                     MTLTextureUsage usage,
                                     NSString* label) {
    id<MTLDevice> dev = instance.GetDevice();
    if (!dev) return nil;
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                           width:std::max(1u, w)
                                                          height:std::max(1u, h)
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (tex) {
        if (label) tex.label = label;
        instance.RegisterAllocation(tex);
    }
    return tex;
}

} // namespace

PresentEnhancer::PresentEnhancer(Instance& instance_) : instance{instance_} {}

PresentEnhancer::~PresentEnhancer() {
    StopAsyncPacer();
    WaitFiQueueIdle();
    DrainAsyncFeedbackHandlers();
    @autoreleasepool {
        bool need_commit = false;
        for (int i = 0; i < 3; ++i) {
            mfx_spatial[i] = nil;
            mfx_spatial_fence[i] = nil;
            mfx_in_tex[i] = nil;
            id obj = mfx_out_tex[i];
            ReleaseObjWithResidency(obj, need_commit);
            mfx_out_tex[i] = nil;
        }
        fg_interpolator = nil;
        fg_fence = nil;
        auto rel_tex = [&](id<MTLTexture> __strong& t) {
            id obj = t;
            ReleaseObjWithResidency(obj, need_commit);
            t = nil;
        };
        auto rel_buf = [&](id<MTLBuffer> __strong& b) {
            id obj = b;
            ReleaseObjWithResidency(obj, need_commit);
            b = nil;
        };
        for (u32 i = 0; i < kFiSnapCount; ++i) {
            rel_tex(fg_composed_tex[i]);
            rel_tex(fg_mid_tex[i]);
            rel_buf(fg_scene_cut_flag[i]);
            fi_consumed_event[i] = nil;
            fi_cmdbufs[i] = nil;
            fi_allocators[i] = nil;
        }
        for (int i = 0; i < 2; ++i) {
            rel_tex(fg_half_color[i]);
            rel_tex(fg_luma4[i]);
            rel_tex(fg_luma16[i]);
        }
        rel_tex(fg_depth_tex);
        rel_tex(fg_motion_tex);
        rel_buf(fg_coarse_mv);
        rel_buf(fg_fine_mv);
        rel_buf(fg_cut_counter);
        rel_buf(fi_inline_buf);
        rel_buf(async_rect_buf);
        async_pacer = nil;
        async_layer = nil;
        fi_compose_event = nil;
        fi_ready_event = nil;
        async_present_event = nil;
        fi_cs_arg_table = nil;
        async_vs_arg_table = nil;
        async_fs_arg_table = nil;
        async_rpd = nil;
        for (u32 i = 0; i < kAsyncPresentSlots; ++i) {
            async_cmdbufs[i] = nil;
            async_allocators[i] = nil;
        }
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
}

void PresentEnhancer::ReleaseObjWithResidency(id __strong& obj, bool& need_commit) {
    if (obj) {
        instance.UnregisterAllocation(obj);
        need_commit = true;
        obj = nil;
    }
}

void PresentEnhancer::SetFrameInterpolation(u32 mode, u32 target_hz, u32 max_hz) noexcept {
    const u32 clamped_mode = (mode != 0u) ? 1u : 0u;
    const u32 clamped_target = (target_hz >= 100u) ? 120u : 60u;
    const u32 clamped_max = std::max<u32>(60u, max_hz);
    if (fi_mode != clamped_mode || fi_target_hz != clamped_target) {
        fg_reset_next = true;
        fg_has_prev = false;
        fg_last_native_time_s = 0.0;
        last_unique_fi_active = false;
    }
    fi_mode = clamped_mode;
    fi_target_hz = clamped_target;
    max_display_hz = clamped_max;
    if (async_pacer) {
        [(RBAzaharMetalDisplayPacer*)async_pacer updateTargetHz:clamped_target];
    }
}

void PresentEnhancer::WaitFiQueueIdle() noexcept {
    const u64 wait_val = fi_ready_seq.load(std::memory_order_acquire);
    if (wait_val > 0u && fi_ready_event && fi_ready_event.signaledValue < wait_val) {
        if (@available(iOS 15.0, *)) {
            [fi_ready_event waitUntilSignaledValue:wait_val timeoutMS:1500];
        }
    }
}

void PresentEnhancer::WaitAsyncPresentIdle() noexcept {
    if (async_present_seq > 0u && async_present_event &&
        async_present_event.signaledValue < async_present_seq) {
        if (@available(iOS 15.0, *)) {
            [async_present_event waitUntilSignaledValue:async_present_seq timeoutMS:1500];
        }
    }
}

void PresentEnhancer::DrainAsyncFeedbackHandlers() noexcept {
    if (!async_handler_state) return;
    std::unique_lock<std::mutex> lk(async_handler_state->mutex);
    async_handler_state->alive = false;
    async_handler_state->cv.wait_for(lk, std::chrono::seconds(2), [&] {
        return async_handler_state->in_flight.load(std::memory_order_acquire) == 0u;
    });
}

void PresentEnhancer::PauseAsyncPacerAndDrain() noexcept {
    async_pacer_enabled.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> tlk(async_tick_mutex);
        active_async_snap = {};
        active_async_phase = 0u;
        active_async_phase_ticks = 0u;
        last_completed_async_seq = 0u;
    }
    {
        std::lock_guard<std::mutex> slk(async_snap_mutex);
        for (u32 i = 0; i < kFiSnapCount; ++i) {
            async_snaps[i] = AsyncFiSnapshot{};
        }
        pacer_in_use_slot = -1;
        async_layer = nil;
        async_latest_seq.store(0u, std::memory_order_release);
    }
    WaitAsyncPresentIdle();
    WaitFiQueueIdle();
}

void PresentEnhancer::StopAsyncPacer() noexcept {
    PauseAsyncPacerAndDrain();
    if (async_pacer) {
        [(RBAzaharMetalDisplayPacer*)async_pacer stop];
        async_pacer = nil;
    }
}

void PresentEnhancer::StartOrUpdateAsyncPacer(u32 target_hz) {
    if (async_paused.load(std::memory_order_acquire)) {
        return;
    }
    if (!async_pacer) {
        async_pacer = [[RBAzaharMetalDisplayPacer alloc] initWithEnhancer:this];
    }
    if (async_pacer) {
        [(RBAzaharMetalDisplayPacer*)async_pacer startWithTargetHz:target_hz];
    }
}

bool PresentEnhancer::EnsureAsyncPresentResources() {
#if RB_HAS_METAL4_SDK
    if (!instance.IsMetal4Active() || !instance.GetPresentQueue4()) {
        return false;
    }
    if (@available(iOS 26.0, *)) {
        if (fi_ready_event && async_present_event && async_vs_arg_table && async_fs_arg_table &&
            async_rect_buf && async_rpd && fi_consumed_event[0] && async_allocators[0] &&
            async_cmdbufs[0] &&
            (!instance.GetFiQueue4() ||
             (fi_compose_event && fi_cs_arg_table && fi_inline_buf && fi_allocators[0] &&
              fi_cmdbufs[0]))) {
            return true;
        }
        @autoreleasepool {
            id<MTLDevice> dev = instance.GetDevice();
            if (!dev) return false;
            fi_ready_event = [dev newSharedEvent];
            async_present_event = [dev newSharedEvent];
            if (fi_ready_event) {
                fi_ready_event.label = @"AzaharMetal.FG.ReadyEvent4";
                fi_ready_event.signaledValue = 0;
            }
            if (async_present_event) {
                async_present_event.label = @"AzaharMetal.FG.AsyncPresentEvent4";
                async_present_event.signaledValue = 0;
            }
            bool ok = (fi_ready_event != nil && async_present_event != nil);
            for (u32 i = 0; i < kFiSnapCount && ok; ++i) {
                fi_consumed_event[i] = [dev newSharedEvent];
                if (fi_consumed_event[i]) {
                    fi_consumed_event[i].label =
                        [NSString stringWithFormat:@"AzaharMetal.FG.ConsumedEvent4.%u", i];
                    fi_consumed_event[i].signaledValue = 0;
                } else {
                    ok = false;
                }
            }
            for (u32 i = 0; i < kAsyncPresentSlots && ok; ++i) {
                async_allocators[i] = [dev newCommandAllocator];
                async_cmdbufs[i] = [dev newCommandBuffer];
                if (!async_allocators[i] || !async_cmdbufs[i]) {
                    ok = false;
                }
            }
            if (ok && instance.GetFiQueue4()) {
                fi_compose_event = [dev newSharedEvent];
                if (fi_compose_event) {
                    fi_compose_event.label = @"AzaharMetal.FG.ComposeEvent4";
                    fi_compose_event.signaledValue = 0;
                }
                for (u32 i = 0; i < kFiSnapCount; ++i) {
                    fi_allocators[i] = [dev newCommandAllocator];
                    fi_cmdbufs[i] = [dev newCommandBuffer];
                    if (!fi_allocators[i] || !fi_cmdbufs[i]) {
                        fi_compose_event = nil;
                        break;
                    }
                }
                if (fi_compose_event) {
                    MTL4ArgumentTableDescriptor* cdesc = [[MTL4ArgumentTableDescriptor alloc] init];
                    cdesc.maxBufferBindCount = 4;
                    cdesc.maxTextureBindCount = 4;
                    cdesc.maxSamplerStateBindCount = 2;
                    NSError* cerr = nil;
                    fi_cs_arg_table = [dev newArgumentTableWithDescriptor:cdesc error:&cerr];
                    fi_inline_buf =
                        [dev newBufferWithLength:(kFiSnapCount * 256u)
                                         options:(MTLResourceStorageModeShared |
                                                  MTLResourceCPUCacheModeWriteCombined)];
                    if (fi_inline_buf) {
                        fi_inline_buf.label = @"AzaharMetal.FG.FiInlineBuf4";
                    }
                    if (!fi_cs_arg_table || !fi_inline_buf) {
                        fi_compose_event = nil;
                        fi_cs_arg_table = nil;
                        fi_inline_buf = nil;
                        for (u32 i = 0; i < kFiSnapCount; ++i) {
                            fi_allocators[i] = nil;
                            fi_cmdbufs[i] = nil;
                        }
                    } else {
                        instance.RegisterAllocation(fi_inline_buf);
                    }
                } else {
                    for (u32 i = 0; i < kFiSnapCount; ++i) {
                        fi_allocators[i] = nil;
                        fi_cmdbufs[i] = nil;
                    }
                }
            }
            if (ok) {
                MTL4ArgumentTableDescriptor* vdesc = [[MTL4ArgumentTableDescriptor alloc] init];
                vdesc.maxBufferBindCount = 1;
                vdesc.maxTextureBindCount = 0;
                vdesc.maxSamplerStateBindCount = 0;
                NSError* verr = nil;
                async_vs_arg_table = [dev newArgumentTableWithDescriptor:vdesc error:&verr];

                MTL4ArgumentTableDescriptor* desc = [[MTL4ArgumentTableDescriptor alloc] init];
                desc.maxBufferBindCount = 2;
                desc.maxTextureBindCount = 4;
                desc.maxSamplerStateBindCount = 2;
                NSError* err = nil;
                async_fs_arg_table = [dev newArgumentTableWithDescriptor:desc error:&err];

                async_rect_buf =
                    [dev newBufferWithLength:(kAsyncPresentSlots * 256u)
                                     options:(MTLResourceStorageModeShared |
                                              MTLResourceCPUCacheModeWriteCombined)];
                if (async_rect_buf) {
                    async_rect_buf.label = @"AzaharMetal.FG.AsyncRectBuf4";
                }
                async_rpd = [[MTL4RenderPassDescriptor alloc] init];
                if (!async_vs_arg_table || !async_fs_arg_table || !async_rect_buf || !async_rpd) {
                    ok = false;
                }
            }
            if (!ok) {
                if (fi_inline_buf) {
                    instance.UnregisterAllocation(fi_inline_buf);
                    instance.CommitResidencyIfNeeded();
                }
                fi_compose_event = nil;
                fi_ready_event = nil;
                async_present_event = nil;
                fi_cs_arg_table = nil;
                fi_inline_buf = nil;
                async_vs_arg_table = nil;
                async_fs_arg_table = nil;
                async_rect_buf = nil;
                async_rpd = nil;
                for (u32 i = 0; i < kFiSnapCount; ++i) {
                    fi_consumed_event[i] = nil;
                    fi_allocators[i] = nil;
                    fi_cmdbufs[i] = nil;
                }
                for (u32 i = 0; i < kAsyncPresentSlots; ++i) {
                    async_allocators[i] = nil;
                    async_cmdbufs[i] = nil;
                }
                return false;
            }
            instance.RegisterAllocation(async_rect_buf);
            fi_compose_seq.store(0u, std::memory_order_relaxed);
            fi_ready_seq.store(0u, std::memory_order_relaxed);
            snap_fi_done_val.fill(0u);
            fi_slot_ready_ticks.fill(0u);
            fi_consumed_seq.fill(0u);
            fi_consumed_next.fill(0u);
            async_slot_ticks.fill(0u);
            async_present_seq = 0u;
            async_slot_cursor = 0u;
            fi_cmd_cursor = 0u;
            fi_snap_cursor = 0u;
            async_publish_seq = 0u;
            return true;
        }
    }
#endif
    return false;
}

void PresentEnhancer::OnPause() noexcept {
    async_paused.store(true, std::memory_order_release);
    StopAsyncPacer();
    fg_reset_next = true;
    fg_has_prev = false;
    fg_last_native_time_s = 0.0;
}

void PresentEnhancer::OnResume() noexcept {
    async_paused.store(false, std::memory_order_release);
}

void PresentEnhancer::OnSurfaceChanged() noexcept {
    PauseAsyncPacerAndDrain();
    fg_reset_next = true;
    fg_has_prev = false;
    fg_last_native_time_s = 0.0;
}

void PresentEnhancer::HandleMemoryWarning(Scheduler& scheduler) {
    StopAsyncPacer();
    ReleaseFiResources(scheduler);
    ReleaseAllSpatial(scheduler);
}

void PresentEnhancer::Shutdown(Scheduler& scheduler) {
    StopAsyncPacer();
    ReleaseFiResources(scheduler);
    ReleaseAllSpatial(scheduler);
    DrainAsyncFeedbackHandlers();
}

void PresentEnhancer::NoteSkippedDuplicate(u32 dups_since_unique) noexcept {
    if (fi_mode == 0u || dups_since_unique >= 10u) {
        last_unique_fi_active = false;
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
    }
}

void PresentEnhancer::UpdateStatus(LiveDebugLogger& live_debug, const char* new_status) {
    if (!new_status) return;
    if (std::strncmp(last_status, new_status, sizeof(last_status)) != 0) {
        std::snprintf(last_status, sizeof(last_status), "%s", new_status);
        live_debug.LogEvent("rb-metal-fi", std::string("status=") + last_status);
    }
}

// ============================================================================
// MetalFX Spatial Upscaling
// ============================================================================

void PresentEnhancer::ReleaseSpatialSlot(Scheduler& scheduler, int slot) {
    if (slot < 0 || slot >= 3) return;
    if (!mfx_out_tex[slot] && !mfx_spatial[slot]) return;
    scheduler.Finish();
    @autoreleasepool {
        mfx_spatial[slot] = nil;
        mfx_spatial_fence[slot] = nil;
        mfx_in_tex[slot] = nil;
        if (mfx_out_tex[slot]) {
            instance.UnregisterAllocation(mfx_out_tex[slot]);
            mfx_out_tex[slot] = nil;
            instance.CommitResidencyIfNeeded();
        }
    }
    mfx_in_w[slot] = mfx_in_h[slot] = mfx_out_w[slot] = mfx_out_h[slot] = 0;
    mfx_fmt[slot] = 0;
    mfx_is_m4[slot] = false;
}

void PresentEnhancer::ReleaseAllSpatial(Scheduler& scheduler) {
    bool any = false;
    for (int i = 0; i < 3; ++i) {
        if (mfx_out_tex[i] || mfx_spatial[i]) any = true;
    }
    if (!any) {
        instance.Metrics().metalfx_spatial_active.store(false, std::memory_order_relaxed);
        return;
    }
    scheduler.Finish();
    @autoreleasepool {
        bool need_commit = false;
        for (int i = 0; i < 3; ++i) {
            mfx_spatial[i] = nil;
            mfx_spatial_fence[i] = nil;
            mfx_in_tex[i] = nil;
            if (mfx_out_tex[i]) {
                instance.UnregisterAllocation(mfx_out_tex[i]);
                mfx_out_tex[i] = nil;
                need_commit = true;
            }
            mfx_in_w[i] = mfx_in_h[i] = mfx_out_w[i] = mfx_out_h[i] = 0;
            mfx_fmt[i] = 0;
            mfx_is_m4[i] = false;
        }
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
    instance.Metrics().metalfx_spatial_active.store(false, std::memory_order_relaxed);
}

id<MTLTexture> PresentEnhancer::PrepareSpatialSlot(Scheduler& scheduler,
                                                   int slot,
                                                   id<MTLTexture> in_tex,
                                                   u32 dst_w,
                                                   u32 dst_h,
                                                   bool& out_active) {
    out_active = false;
    if (slot < 0 || slot >= 3) return in_tex;
    if (!metalfx_spatial_enabled || !instance.SupportsMetalFXSpatial() || !in_tex) {
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const MTLPixelFormat fmt = in_tex.pixelFormat;
    if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm) {
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const u32 in_w = static_cast<u32>(in_tex.width);
    const u32 in_h = static_cast<u32>(in_tex.height);
    if (in_w < 32u || in_h < 32u || dst_w <= in_w || dst_h <= in_h) {
        // At 10x IR (or matching/downscaled output), skip MetalFX Spatial with zero allocs.
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const u32 out_w = std::min<u32>(std::min<u32>(dst_w, in_w * 4u), 3840u);
    const u32 out_h = std::min<u32>(std::min<u32>(dst_h, in_h * 4u), 3840u);
    if (out_w <= in_w || out_h <= in_h) {
        ReleaseSpatialSlot(scheduler, slot);
        return in_tex;
    }

    const bool want_m4 = instance.IsMetal4Active();
    if (mfx_spatial[slot] && mfx_out_tex[slot] &&
        mfx_in_w[slot] == in_w && mfx_in_h[slot] == in_h &&
        mfx_out_w[slot] == out_w && mfx_out_h[slot] == out_h &&
        mfx_fmt[slot] == static_cast<u64>(fmt) &&
        mfx_is_m4[slot] == want_m4) {
        mfx_in_tex[slot] = in_tex;
        out_active = true;
        return mfx_out_tex[slot];
    }

    ReleaseSpatialSlot(scheduler, slot);
    Instance::EnsureMetalFXLoaded();

#if AZAHAR_HAS_METALFX_SDK
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        Class desc_cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
        if (!dev || !desc_cls || ![desc_cls supportsDevice:dev]) {
            return in_tex;
        }
        MTLFXSpatialScalerDescriptor* desc = [[MTLFXSpatialScalerDescriptor alloc] init];
        desc.inputWidth = in_w;
        desc.inputHeight = in_h;
        desc.outputWidth = out_w;
        desc.outputHeight = out_h;
        desc.colorTextureFormat = fmt;
        desc.outputTextureFormat = fmt;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;

        id scaler = nil;
        id<MTLFence> fence = nil;
        MTLTextureUsage out_usage =
            MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        bool built_m4 = false;

#if RB_HAS_METAL4_SDK
        if (want_m4) {
            if (@available(iOS 26.0, *)) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                if (comp4 &&
                    [desc_cls respondsToSelector:@selector(supportsMetal4FX:)] &&
                    [desc_cls supportsMetal4FX:dev] &&
                    [desc respondsToSelector:@selector(newSpatialScalerWithDevice:compiler:)]) {
                    id<MTL4FXSpatialScaler> s4 =
                        [desc newSpatialScalerWithDevice:dev compiler:comp4];
                    if (s4) {
                        fence = [dev newFence];
                        if (fence) s4.fence = fence;
                        out_usage |= s4.outputTextureUsage;
                        scaler = s4;
                        built_m4 = true;
                    }
                }
            }
        }
#endif
        if (!scaler) {
            if (@available(iOS 16.0, *)) {
                id<MTLFXSpatialScaler> s3 = [desc newSpatialScalerWithDevice:dev];
                if (!s3) return in_tex;
                out_usage |= s3.outputTextureUsage;
                scaler = s3;
                built_m4 = false;
            } else {
                return in_tex;
            }
        }

        NSString* label = (slot == 0) ? @"AzaharMetal.MFXSpatial.TopL"
                          : (slot == 1) ? @"AzaharMetal.MFXSpatial.TopR"
                                        : @"AzaharMetal.MFXSpatial.Bottom";
        id<MTLTexture> out_tex = MakePrivateTex(instance, fmt, out_w, out_h, out_usage, label);
        if (!out_tex) return in_tex;

        mfx_spatial[slot] = scaler;
        mfx_spatial_fence[slot] = fence;
        mfx_in_tex[slot] = in_tex;
        mfx_out_tex[slot] = out_tex;
        mfx_in_w[slot] = in_w;
        mfx_in_h[slot] = in_h;
        mfx_out_w[slot] = out_w;
        mfx_out_h[slot] = out_h;
        mfx_fmt[slot] = static_cast<u64>(fmt);
        mfx_is_m4[slot] = built_m4;
        out_active = true;
        return out_tex;
    }
#else
    return in_tex;
#endif
}

void PresentEnhancer::EncodeSpatial(id cmd_obj, bool is_m4, const std::array<bool, 3>& active_slots) {
#if AZAHAR_HAS_METALFX_SDK
    if (!cmd_obj) return;
    for (int s = 0; s < 3; ++s) {
        if (!active_slots[s] || !mfx_spatial[s] || !mfx_in_tex[s] || !mfx_out_tex[s]) {
            mfx_in_tex[s] = nil;
            continue;
        }
        id<MTLTexture> in_tex = mfx_in_tex[s];
        id<MTLTexture> out_tex = mfx_out_tex[s];
#if RB_HAS_METAL4_SDK
        if (is_m4 && mfx_is_m4[s]) {
            if (@available(iOS 26.0, *)) {
                id<MTL4FXSpatialScaler> s4 = mfx_spatial[s];
                s4.colorTexture = in_tex;
                s4.outputTexture = out_tex;
                [s4 encodeToCommandBuffer:(id<MTL4CommandBuffer>)cmd_obj];
                s4.colorTexture = nil;
                s4.outputTexture = nil;
                mfx_in_tex[s] = nil;
                continue;
            }
        }
#endif
        if (!is_m4 && !mfx_is_m4[s]) {
            if (@available(iOS 16.0, *)) {
                id<MTLFXSpatialScaler> s3 = mfx_spatial[s];
                s3.colorTexture = in_tex;
                s3.outputTexture = out_tex;
                [s3 encodeToCommandBuffer:(id<MTLCommandBuffer>)cmd_obj];
                s3.colorTexture = nil;
                s3.outputTexture = nil;
            }
        }
        mfx_in_tex[s] = nil;
    }
#else
    (void)cmd_obj;
    (void)is_m4;
    (void)active_slots;
#endif
}

// ============================================================================
// MetalFX Frame Interpolation (Opt-In, 3-CB Split)
// ============================================================================

bool PresentEnhancer::EnsureFiPipelines() {
    if (fg_pipelines_init) {
        return fg_copy_pso != nil && fg_copy_cut_pso != nil &&
               fg_luma_pso != nil && fg_coarse_pso != nil &&
               fg_fine_pso != nil && fg_upsample_pso != nil;
    }
    fg_pipelines_init = true;
    id<MTLDevice> dev = instance.GetDevice();
    id<MTLLibrary> lib = instance.GetDefaultLibrary();
    if (!dev || !lib) return false;

    @autoreleasepool {
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                auto make_r4 = [&](NSString* vname, NSString* fname) -> id<MTLRenderPipelineState> {
                    if (!comp4) return nil;
                    MTL4LibraryFunctionDescriptor* vfd = [[MTL4LibraryFunctionDescriptor alloc] init];
                    vfd.library = lib;
                    vfd.name = vname;
                    MTL4LibraryFunctionDescriptor* ffd = [[MTL4LibraryFunctionDescriptor alloc] init];
                    ffd.library = lib;
                    ffd.name = fname;
                    MTL4RenderPipelineDescriptor* desc = [[MTL4RenderPipelineDescriptor alloc] init];
                    desc.vertexFunctionDescriptor = vfd;
                    desc.fragmentFunctionDescriptor = ffd;
                    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                    NSError* err = nil;
                    return [comp4 newRenderPipelineStateWithDescriptor:desc
                                                   compilerTaskOptions:nil
                                                                 error:&err];
                };
                auto make_c4 = [&](NSString* name) -> id<MTLComputePipelineState> {
                    if (!comp4) return nil;
                    MTL4LibraryFunctionDescriptor* cfd = [[MTL4LibraryFunctionDescriptor alloc] init];
                    cfd.library = lib;
                    cfd.name = name;
                    MTL4ComputePipelineDescriptor* desc = [[MTL4ComputePipelineDescriptor alloc] init];
                    desc.computeFunctionDescriptor = cfd;
                    NSError* err = nil;
                    return [comp4 newComputePipelineStateWithDescriptor:desc
                                                    compilerTaskOptions:nil
                                                                  error:&err];
                };
                fg_copy_pso = make_r4(@"azahar_fg_copy_vert", @"azahar_fg_copy_frag");
                fg_copy_cut_pso = make_r4(@"azahar_fg_copy_vert", @"azahar_fg_copy_cut_frag");
                fg_luma_pso = make_c4(@"azahar_fg_luma_pyramid");
                fg_coarse_pso = make_c4(@"azahar_fg_block_match_coarse");
                fg_fine_pso = make_c4(@"azahar_fg_block_match_fine");
                fg_upsample_pso = make_c4(@"azahar_fg_upsample_mv");
            }
#endif
        } else {
            auto make_r3 = [&](NSString* vname, NSString* fname) -> id<MTLRenderPipelineState> {
                id<MTLFunction> vf = [lib newFunctionWithName:vname];
                id<MTLFunction> ff = [lib newFunctionWithName:fname];
                if (!vf || !ff) return nil;
                MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
                desc.vertexFunction = vf;
                desc.fragmentFunction = ff;
                desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                NSError* err = nil;
                return [dev newRenderPipelineStateWithDescriptor:desc error:&err];
            };
            auto make_c3 = [&](NSString* name) -> id<MTLComputePipelineState> {
                id<MTLFunction> fn = [lib newFunctionWithName:name];
                if (!fn) return nil;
                NSError* err = nil;
                return [dev newComputePipelineStateWithFunction:fn error:&err];
            };
            fg_copy_pso = make_r3(@"azahar_fg_copy_vert", @"azahar_fg_copy_frag");
            fg_copy_cut_pso = make_r3(@"azahar_fg_copy_vert", @"azahar_fg_copy_cut_frag");
            fg_luma_pso = make_c3(@"azahar_fg_luma_pyramid");
            fg_coarse_pso = make_c3(@"azahar_fg_block_match_coarse");
            fg_fine_pso = make_c3(@"azahar_fg_block_match_fine");
            fg_upsample_pso = make_c3(@"azahar_fg_upsample_mv");
        }
    }

    return fg_copy_pso != nil && fg_copy_cut_pso != nil &&
           fg_luma_pso != nil && fg_coarse_pso != nil &&
           fg_fine_pso != nil && fg_upsample_pso != nil;
}

void PresentEnhancer::ReleaseFiResources(Scheduler& scheduler) {
    bool has_ring = false;
    for (u32 i = 0; i < kFiSnapCount; ++i) {
        if (fg_composed_tex[i] != nil || fg_mid_tex[i] != nil ||
            fg_scene_cut_flag[i] != nil || fi_consumed_event[i] != nil) {
            has_ring = true;
            break;
        }
    }
    bool has_async_slots = false;
    for (u32 i = 0; i < kAsyncPresentSlots; ++i) {
        if (async_allocators[i] != nil || async_cmdbufs[i] != nil) {
            has_async_slots = true;
            break;
        }
    }
    const bool has_any =
        has_ring || has_async_slots || async_pacer != nil ||
        fi_compose_event != nil || fi_ready_event != nil || async_present_event != nil ||
        fi_cs_arg_table != nil || fi_inline_buf != nil ||
        async_vs_arg_table != nil || async_fs_arg_table != nil ||
        async_rect_buf != nil || async_rpd != nil ||
        fg_interpolator != nil || fg_depth_tex != nil || fg_motion_tex != nil ||
        fg_half_color[0] != nil || fg_half_color[1] != nil ||
        fg_luma4[0] != nil || fg_luma4[1] != nil ||
        fg_luma16[0] != nil || fg_luma16[1] != nil ||
        fg_coarse_mv != nil || fg_fine_mv != nil || fg_cut_counter != nil;
    if (!has_any) {
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return;
    }

    StopAsyncPacer();
    scheduler.Finish();
    WaitFiQueueIdle();
    @autoreleasepool {
        bool need_commit = false;
        fg_interpolator = nil;
        fg_fence = nil;
        auto rel_tex = [&](id<MTLTexture> __strong& t) {
            id obj = t;
            ReleaseObjWithResidency(obj, need_commit);
            t = nil;
        };
        auto rel_buf = [&](id<MTLBuffer> __strong& b) {
            id obj = b;
            ReleaseObjWithResidency(obj, need_commit);
            b = nil;
        };
        for (u32 i = 0; i < kFiSnapCount; ++i) {
            rel_tex(fg_composed_tex[i]);
            rel_tex(fg_mid_tex[i]);
            rel_buf(fg_scene_cut_flag[i]);
            fi_consumed_event[i] = nil;
            fi_cmdbufs[i] = nil;
            fi_allocators[i] = nil;
        }
        for (int i = 0; i < 2; ++i) {
            rel_tex(fg_half_color[i]);
            rel_tex(fg_luma4[i]);
            rel_tex(fg_luma16[i]);
        }
        rel_tex(fg_depth_tex);
        rel_tex(fg_motion_tex);
        rel_buf(fg_coarse_mv);
        rel_buf(fg_fine_mv);
        rel_buf(fg_cut_counter);
        rel_buf(fi_inline_buf);
        rel_buf(async_rect_buf);
        fi_compose_event = nil;
        fi_ready_event = nil;
        async_present_event = nil;
        fi_cs_arg_table = nil;
        async_vs_arg_table = nil;
        async_fs_arg_table = nil;
        async_rpd = nil;
        async_layer = nil;
        for (u32 i = 0; i < kAsyncPresentSlots; ++i) {
            async_cmdbufs[i] = nil;
            async_allocators[i] = nil;
        }
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
    fi_compose_seq.store(0u, std::memory_order_relaxed);
    fi_ready_seq.store(0u, std::memory_order_relaxed);
    snap_fi_done_val.fill(0u);
    fi_slot_ready_ticks.fill(0u);
    fi_consumed_seq.fill(0u);
    fi_consumed_next.fill(0u);
    async_slot_ticks.fill(0u);
    async_present_seq = 0u;
    async_slot_cursor = 0u;
    fi_cmd_cursor = 0u;
    fi_snap_cursor = 0u;
    async_publish_seq = 0u;
    async_latest_seq.store(0u, std::memory_order_relaxed);
    fg_box_x = fg_box_y = 0;
    fg_w = fg_h = 0;
    fg_mv_w = fg_mv_h = fg_interp_w = fg_interp_h = 0;
    fg_coarse_bx = fg_coarse_by = fg_fine_bx = fg_fine_by = 0;
    fg_has_prev = false;
    fg_depth_cleared = false;
    fg_reset_next = true;
    fg_slot = 0;
    last_unique_fi_active = false;
    instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
}

bool PresentEnhancer::EnsureFiResources(Scheduler& scheduler, u32 surf_w, u32 surf_h) {
    if (surf_w < 128u || surf_h < 128u || surf_w > 4096u || surf_h > 4096u) {
        return false;
    }
    if (!EnsureFiPipelines()) {
        return false;
    }
    const bool want_m4 = instance.IsMetal4Active();
    if (fg_interpolator && fg_w == surf_w && fg_h == surf_h && fg_uses_metal4 == want_m4) {
        return true;
    }

    ReleaseFiResources(scheduler);
    Instance::EnsureMetalFXLoaded();

#if AZAHAR_HAS_METALFX_SDK
    if (@available(iOS 26.0, *)) {
        @autoreleasepool {
            id<MTLDevice> dev = instance.GetDevice();
            Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
            if (!dev || !cls || ![cls supportsDevice:dev]) {
                return false;
            }

            const u32 mv_w = std::max<u32>(surf_w / 4u, 16u);
            const u32 mv_h = std::max<u32>(surf_h / 4u, 16u);
            const u32 interp_w = mv_w * 2u;
            const u32 interp_h = mv_h * 2u;
            const u32 l16_w = std::max<u32>(mv_w / 4u, 8u);
            const u32 l16_h = std::max<u32>(mv_h / 4u, 8u);

            MTLFXFrameInterpolatorDescriptor* desc =
                [[MTLFXFrameInterpolatorDescriptor alloc] init];
            desc.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
            desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
            desc.depthTextureFormat = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.inputWidth = mv_w;
            desc.inputHeight = mv_h;
            desc.outputWidth = interp_w;
            desc.outputHeight = interp_h;

            id fi_obj = nil;
            id<MTLFence> fence = nil;
            MTLTextureUsage color_u = MTLTextureUsageShaderRead;
            MTLTextureUsage out_u = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            MTLTextureUsage depth_u = MTLTextureUsageShaderRead;
            MTLTextureUsage motion_u = MTLTextureUsageShaderRead;
            bool built_m4 = false;

#if RB_HAS_METAL4_SDK
            if (want_m4) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                if (comp4 &&
                    [cls respondsToSelector:@selector(supportsMetal4FX:)] &&
                    [cls supportsMetal4FX:dev] &&
                    [desc respondsToSelector:@selector(newFrameInterpolatorWithDevice:compiler:)]) {
                    id<MTL4FXFrameInterpolator> fi4 =
                        [desc newFrameInterpolatorWithDevice:dev compiler:comp4];
                    if (fi4) {
                        fence = [dev newFence];
                        if (fence) fi4.fence = fence;
                        color_u = fi4.colorTextureUsage;
                        out_u = fi4.outputTextureUsage;
                        depth_u = fi4.depthTextureUsage;
                        motion_u = fi4.motionTextureUsage;
                        fi_obj = fi4;
                        built_m4 = true;
                    }
                }
            }
#endif
            if (!fi_obj) {
                id<MTLFXFrameInterpolator> fi3 = [desc newFrameInterpolatorWithDevice:dev];
                if (!fi3) return false;
                color_u = fi3.colorTextureUsage;
                out_u = fi3.outputTextureUsage;
                depth_u = fi3.depthTextureUsage;
                motion_u = fi3.motionTextureUsage;
                fi_obj = fi3;
                built_m4 = false;
            }

            const MTLTextureUsage native_u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            const MTLTextureUsage half_u =
                color_u | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
            const MTLTextureUsage mid_u = out_u | MTLTextureUsageShaderRead;
            const MTLTextureUsage depth_final_u = depth_u | MTLTextureUsageRenderTarget;
            const MTLTextureUsage motion_final_u = motion_u | MTLTextureUsageShaderWrite |
                                                   MTLTextureUsageShaderRead |
                                                   MTLTextureUsageRenderTarget;

            // 4-slot snapshot ring for Metal 4 decoupled presentation (only 1 slot allocated on Metal 3).
            const u32 ring_slots = (built_m4 && instance.GetPresentQueue4() != nil) ? kFiSnapCount : 1u;
            bool ring_ok = true;
            for (u32 i = 0; i < ring_slots; ++i) {
                fg_composed_tex[i] = MakePrivateTex(
                    instance, MTLPixelFormatBGRA8Unorm, surf_w, surf_h, native_u,
                    [NSString stringWithFormat:@"AzaharMetal.FG.Composed.%u", i]);
                fg_mid_tex[i] = MakePrivateTex(
                    instance, MTLPixelFormatBGRA8Unorm, interp_w, interp_h, mid_u,
                    [NSString stringWithFormat:@"AzaharMetal.FG.Mid.%u", i]);
                fg_scene_cut_flag[i] =
                    [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];
                if (!fg_composed_tex[i] || !fg_mid_tex[i] || !fg_scene_cut_flag[i]) {
                    ring_ok = false;
                    break;
                }
                instance.RegisterAllocation(fg_scene_cut_flag[i]);
            }
            for (int i = 0; i < 2; ++i) {
                fg_half_color[i] =
                    MakePrivateTex(instance, MTLPixelFormatBGRA8Unorm, interp_w, interp_h, half_u,
                                   i == 0 ? @"AzaharMetal.FG.Half0" : @"AzaharMetal.FG.Half1");
                fg_luma4[i] = MakePrivateTex(instance, MTLPixelFormatR8Unorm, mv_w, mv_h,
                                             MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                             @"AzaharMetal.FG.Luma4");
                fg_luma16[i] = MakePrivateTex(
                    instance, MTLPixelFormatR8Unorm, l16_w, l16_h,
                    MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                    @"AzaharMetal.FG.Luma16");
            }
            fg_depth_tex = MakePrivateTex(instance, MTLPixelFormatR32Float, mv_w, mv_h,
                                          depth_final_u, @"AzaharMetal.FG.Depth");
            fg_motion_tex = MakePrivateTex(instance, MTLPixelFormatRG16Float, mv_w, mv_h,
                                           motion_final_u, @"AzaharMetal.FG.Motion");

            fg_coarse_bx = (l16_w + 7u) / 8u;
            fg_coarse_by = (l16_h + 7u) / 8u;
            fg_fine_bx = (mv_w + 7u) / 8u;
            fg_fine_by = (mv_h + 7u) / 8u;

            fg_coarse_mv = [dev
                newBufferWithLength:std::max<size_t>(size_t(fg_coarse_bx) * fg_coarse_by * 8u, 16u)
                            options:MTLResourceStorageModePrivate];
            fg_fine_mv = [dev
                newBufferWithLength:std::max<size_t>(size_t(fg_fine_bx) * fg_fine_by * 8u, 16u)
                            options:MTLResourceStorageModePrivate];
            fg_cut_counter = [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];

            if (!ring_ok || !fg_half_color[0] || !fg_half_color[1] ||
                !fg_luma4[0] || !fg_luma4[1] || !fg_luma16[0] || !fg_luma16[1] ||
                !fg_depth_tex || !fg_motion_tex ||
                !fg_coarse_mv || !fg_fine_mv || !fg_cut_counter) {
                ReleaseFiResources(scheduler);
                return false;
            }

            instance.RegisterAllocation(fg_coarse_mv);
            instance.RegisterAllocation(fg_fine_mv);
            instance.RegisterAllocation(fg_cut_counter);

            fg_interpolator = fi_obj;
            fg_fence = fence;
            fg_uses_metal4 = built_m4;
            fg_w = surf_w;
            fg_h = surf_h;
            fg_mv_w = mv_w;
            fg_mv_h = mv_h;
            fg_interp_w = interp_w;
            fg_interp_h = interp_h;
            fg_depth_cleared = false;
            fg_has_prev = false;
            fg_reset_next = true;
            fg_slot = 0;
            return true;
        }
    }
#endif
    return false;
}

FiFramePlan PresentEnhancer::EvaluateFiFrame(Scheduler& scheduler,
                                             u32 fi_box_x,
                                             u32 fi_box_y,
                                             u32 fi_box_w,
                                             u32 fi_box_h,
                                             bool has_external_display,
                                             double frame_limit_pct,
                                             u32 dups_before_unique,
                                             LiveDebugLogger& live_debug) {
    FiFramePlan plan{};
    if (fi_mode == 0u) {
        if (fg_interpolator || fg_composed_tex[0] || async_pacer) {
            ReleaseFiResources(scheduler);
        }
        UpdateStatus(live_debug, "off");
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    if (IsThermalOrPowerConstrained()) {
        ReleaseFiResources(scheduler);
        plan.status = "paused_thermal";
        UpdateStatus(live_debug, plan.status);
        return plan;
    }
    if (has_external_display) {
        ReleaseFiResources(scheduler);
        plan.status = "bypass:airplay";
        UpdateStatus(live_debug, plan.status);
        return plan;
    }
    if (frame_limit_pct <= 0.0 || frame_limit_pct > 105.0) {
        if (async_pacer_enabled.load(std::memory_order_acquire)) {
            PauseAsyncPacerAndDrain();
        }
        plan.status = "bypass:fast_forward";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }
    if (fi_target_hz >= 100u && max_display_hz < 100u) {
        ReleaseFiResources(scheduler);
        plan.status = "unsupported_60hz";
        UpdateStatus(live_debug, plan.status);
        return plan;
    }
    if (!instance.SupportsMetalFXFrameInterp()) {
        if (async_pacer_enabled.load(std::memory_order_acquire)) {
            PauseAsyncPacerAndDrain();
        }
        plan.status = "unsupported_ios";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    // Resuming from a static screen / pause (>100ms without unique frame): reset temporal history.
    if (dups_before_unique >= 6u) {
        fg_has_prev = false;
        fg_reset_next = true;
    }
    const u32 frame_step = (dups_before_unique >= 1u && dups_before_unique < 6u)
                               ? std::min<u32>(dups_before_unique + 1u, 3u)
                               : 1u;
    if (fi_target_hz < 100u && frame_step == 1u) {
        if (async_pacer_enabled.load(std::memory_order_acquire)) {
            PauseAsyncPacerAndDrain();
        }
        plan.status = "bypass:native_at_60hz";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }

    if (!EnsureFiResources(scheduler, fi_box_w, fi_box_h)) {
        if (async_pacer_enabled.load(std::memory_order_acquire)) {
            PauseAsyncPacerAndDrain();
        }
        plan.status = "init_failed";
        UpdateStatus(live_debug, plan.status);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return plan;
    }
    if (fi_box_x != fg_box_x || fi_box_y != fg_box_y) {
        fg_box_x = fi_box_x;
        fg_box_y = fi_box_y;
        fg_has_prev = false;
        fg_reset_next = true;
    }

    const double now_s = CACurrentMediaTime();
    const double dt_s = (fg_last_native_time_s > 0.0) ? (now_s - fg_last_native_time_s) : 0.0;
    fg_last_native_time_s = now_s;

    const bool steady_dt = (dt_s >= 0.001 && dt_s <= 0.140);
    if (!steady_dt) {
        fg_reset_next = true;
    }

    constexpr double kBasePeriodS = 1.0 / 59.831223;
    plan.run_fi = true;
    plan.frame_step = frame_step;
    plan.nom_dt_s = kBasePeriodS * static_cast<double>(frame_step);
    plan.min_duration_s = (frame_step >= 2u) ? 0.012 : 0.005;
    plan.do_interp = fg_has_prev && steady_dt;
    plan.reset_history = fg_reset_next;
    plan.status = fg_uses_metal4 ? "active_metal4" : "active_metal3";
    return plan;
}

void PresentEnhancer::ClearDepthOnce(id cmd_obj, bool is_m4) {
    if (fg_depth_cleared || !fg_depth_tex || !cmd_obj) return;
#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            MTL4RenderPassDescriptor* drp = [[MTL4RenderPassDescriptor alloc] init];
            drp.colorAttachments[0].texture = fg_depth_tex;
            drp.colorAttachments[0].loadAction = MTLLoadActionClear;
            drp.colorAttachments[0].storeAction = MTLStoreActionStore;
            drp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
            id<MTL4RenderCommandEncoder> denc =
                [(id<MTL4CommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:drp];
            [denc endEncoding];
        }
    } else
#endif
    {
        MTLRenderPassDescriptor* drp = [MTLRenderPassDescriptor renderPassDescriptor];
        drp.colorAttachments[0].texture = fg_depth_tex;
        drp.colorAttachments[0].loadAction = MTLLoadActionClear;
        drp.colorAttachments[0].storeAction = MTLStoreActionStore;
        drp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
        id<MTLRenderCommandEncoder> denc =
            [(id<MTLCommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:drp];
        [denc endEncoding];
    }
    fg_depth_cleared = true;
}

void PresentEnhancer::EncodeFlowAndInterpolate(Scheduler& scheduler,
                                               id cmd_obj,
                                               bool is_m4,
                                               u32 curr,
                                               u32 prev,
                                               u32 snap_idx,
                                               const FiFramePlan& plan,
                                               id override_cs_arg_table,
                                               u64 override_inline_gpu,
                                               void* override_inline_cpu) {
    if (!cmd_obj || snap_idx >= kFiSnapCount) return;
    id<MTLTexture> comp_tex = fg_composed_tex[snap_idx];
    id<MTLTexture> mid_tex = fg_mid_tex[snap_idx];
    id<MTLBuffer> cut_buf = fg_scene_cut_flag[snap_idx];
    if (!comp_tex || !mid_tex || !cut_buf) return;
#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cmd_obj;
            id<MTL4ComputeCommandEncoder> enc = [cb4 computeCommandEncoder];
            if (enc) {
                enc.label = @"AzaharMetal.FG.LumaFlow4";
                [enc barrierAfterQueueStages:(MTLStageFragment | MTLStageDispatch)
                                beforeStages:(MTLStageDispatch | MTLStageBlit)
                           visibilityOptions:MTL4VisibilityOptionDevice];
                id<MTL4ArgumentTable> tc =
                    (id<MTL4ArgumentTable>)(override_cs_arg_table
                                                 ? override_cs_arg_table
                                                 : scheduler.PresentCsArgTable());
                [enc setArgumentTable:tc];

                [enc setComputePipelineState:fg_luma_pso];
                [tc setTexture:comp_tex.gpuResourceID atIndex:0];
                [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                [tc setTexture:fg_luma16[curr].gpuResourceID atIndex:2];
                [tc setTexture:fg_half_color[curr].gpuResourceID atIndex:3];
                [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1)
                    threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                if (plan.do_interp) {
                    u64 u_gpu = override_inline_gpu;
                    void* u_cpu = override_inline_cpu;
                    if (!u_cpu || u_gpu == 0u) {
                        const auto inline_alloc = scheduler.AllocateInline4(256u, 16u);
                        u_gpu = inline_alloc.first;
                        u_cpu = inline_alloc.second;
                    }
                    if (u_cpu) {
                        u8* pbase = static_cast<u8*>(u_cpu);
                        AzaharFGMatchParams coarse_p = {
                            static_cast<u32>(fg_luma16[curr].width),
                            static_cast<u32>(fg_luma16[curr].height),
                            fg_coarse_bx, fg_coarse_by, 0u, 0u, 1u, 0u};
                        AzaharFGMatchParams fine_p = {
                            fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by,
                            fg_coarse_bx, fg_coarse_by, 4u, 0u};
                        u32 dims[4] = {fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by};
                        std::memcpy(pbase + 0, &coarse_p, sizeof(coarse_p));
                        std::memcpy(pbase + 64, &fine_p, sizeof(fine_p));
                        std::memcpy(pbase + 128, dims, sizeof(dims));

                        [enc fillBuffer:fg_cut_counter range:NSMakeRange(0, 16) value:0];
                        [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        [enc setComputePipelineState:fg_coarse_pso];
                        [tc setTexture:fg_luma16[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma16[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 0) atIndex:0];
                        [tc setAddress:fg_coarse_mv.gpuAddress atIndex:1];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_coarse_bx, fg_coarse_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        [enc setComputePipelineState:fg_fine_pso];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 64) atIndex:0];
                        [tc setAddress:fg_coarse_mv.gpuAddress atIndex:1];
                        [tc setAddress:fg_fine_mv.gpuAddress atIndex:2];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:3];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        [enc setComputePipelineState:fg_upsample_pso];
                        [tc setAddress:fg_fine_mv.gpuAddress atIndex:0];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:1];
                        [tc setAddress:cut_buf.gpuAddress atIndex:2];
                        [tc setAddress:(u_gpu + 128) atIndex:3];
                        [tc setTexture:fg_motion_tex.gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:2];
                        [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u,
                                                              (fg_mv_h + 15u) / 16u, 1)
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    }
                    // Make fg_half_color[curr] & fg_motion_tex visible to MTL4FXFrameInterpolator.
                    [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                          beforeQueueStages:MTLStageAll
                          visibilityOptions:MTL4VisibilityOptionDevice];
                }
                [enc endEncoding];
            }

            if (plan.do_interp) {
#if AZAHAR_HAS_METALFX_SDK
                if (fg_uses_metal4 && fg_interpolator) {
                    id<MTL4FXFrameInterpolator> fi4 = fg_interpolator;
                    fi4.colorTexture = fg_half_color[curr];
                    fi4.prevColorTexture = fg_half_color[prev];
                    fi4.depthTexture = fg_depth_tex;
                    fi4.motionTexture = fg_motion_tex;
                    fi4.outputTexture = mid_tex;
                    fi4.motionVectorScaleX = 1.0f;
                    fi4.motionVectorScaleY = 1.0f;
                    fi4.deltaTime = static_cast<float>(plan.nom_dt_s);
                    fi4.nearPlane = 0.1f;
                    fi4.farPlane = 1000.0f;
                    fi4.fieldOfView = 60.0f;
                    fi4.aspectRatio =
                        static_cast<float>(fg_interp_w) / static_cast<float>(std::max(1u, fg_interp_h));
                    fi4.jitterOffsetX = 0.0f;
                    fi4.jitterOffsetY = 0.0f;
                    fi4.depthReversed = NO;
                    fi4.shouldResetHistory = plan.reset_history;
                    [fi4 encodeToCommandBuffer:cb4];
                    fi4.colorTexture = nil;
                    fi4.prevColorTexture = nil;
                    fi4.depthTexture = nil;
                    fi4.motionTexture = nil;
                    fi4.outputTexture = nil;
                }
#endif
                fg_reset_next = false;
            }
        }
        return;
    }
#endif

    // Metal 3 path
    id<MTLCommandBuffer> cb3 = (id<MTLCommandBuffer>)cmd_obj;
    {
        id<MTLComputeCommandEncoder> enc = [cb3 computeCommandEncoder];
        [enc setComputePipelineState:fg_luma_pso];
        [enc setTexture:comp_tex atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setTexture:fg_luma16[curr] atIndex:2];
        [enc setTexture:fg_half_color[curr] atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
    }

    if (plan.do_interp) {
        id<MTLBlitCommandEncoder> blit = [cb3 blitCommandEncoder];
        [blit fillBuffer:fg_cut_counter range:NSMakeRange(0, 16) value:0];
        [blit endEncoding];

        id<MTLComputeCommandEncoder> enc = [cb3 computeCommandEncoder];
        AzaharFGMatchParams coarse_p = {
            static_cast<u32>(fg_luma16[curr].width),
            static_cast<u32>(fg_luma16[curr].height),
            fg_coarse_bx, fg_coarse_by, 0u, 0u, 1u, 0u};
        [enc setComputePipelineState:fg_coarse_pso];
        [enc setTexture:fg_luma16[curr] atIndex:0];
        [enc setTexture:fg_luma16[prev] atIndex:1];
        [enc setBytes:&coarse_p length:sizeof(coarse_p) atIndex:0];
        [enc setBuffer:fg_coarse_mv offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(fg_coarse_bx, fg_coarse_by, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        AzaharFGMatchParams fine_p = {
            fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by,
            fg_coarse_bx, fg_coarse_by, 4u, 0u};
        [enc setComputePipelineState:fg_fine_pso];
        [enc setTexture:fg_luma4[curr] atIndex:0];
        [enc setTexture:fg_luma4[prev] atIndex:1];
        [enc setBytes:&fine_p length:sizeof(fine_p) atIndex:0];
        [enc setBuffer:fg_coarse_mv offset:0 atIndex:1];
        [enc setBuffer:fg_fine_mv offset:0 atIndex:2];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        u32 dims[4] = {fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by};
        [enc setComputePipelineState:fg_upsample_pso];
        [enc setBuffer:fg_fine_mv offset:0 atIndex:0];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:1];
        [enc setBuffer:cut_buf offset:0 atIndex:2];
        [enc setBytes:dims length:sizeof(dims) atIndex:3];
        [enc setTexture:fg_motion_tex atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setTexture:fg_luma4[prev] atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];

#if AZAHAR_HAS_METALFX_SDK
        if (@available(iOS 26.0, *)) {
            if (!fg_uses_metal4 && fg_interpolator) {
                id<MTLFXFrameInterpolator> fi3 = fg_interpolator;
                fi3.colorTexture = fg_half_color[curr];
                fi3.prevColorTexture = fg_half_color[prev];
                fi3.depthTexture = fg_depth_tex;
                fi3.motionTexture = fg_motion_tex;
                fi3.outputTexture = mid_tex;
                fi3.motionVectorScaleX = 1.0f;
                fi3.motionVectorScaleY = 1.0f;
                fi3.deltaTime = static_cast<float>(plan.nom_dt_s);
                fi3.nearPlane = 0.1f;
                fi3.farPlane = 1000.0f;
                fi3.fieldOfView = 60.0f;
                fi3.aspectRatio =
                    static_cast<float>(fg_interp_w) / static_cast<float>(std::max(1u, fg_interp_h));
                fi3.jitterOffsetX = 0.0f;
                fi3.jitterOffsetY = 0.0f;
                fi3.depthReversed = NO;
                fi3.shouldResetHistory = plan.reset_history;
                [fi3 encodeToCommandBuffer:cb3];
                fi3.colorTexture = nil;
                fi3.prevColorTexture = nil;
                fi3.depthTexture = nil;
                fi3.motionTexture = nil;
                fi3.outputTexture = nil;
            }
        }
#endif
        fg_reset_next = false;
    }
}

void PresentEnhancer::EncodeCopyPass(Scheduler& scheduler,
                                     id cmd_obj,
                                     bool is_m4,
                                     id<MTLTexture> dst_tex,
                                     u32 snap_idx,
                                     bool use_cut_mid,
                                     const std::array<float, 4>& rect_ndc,
                                     const std::array<float, 4>& bg_color) {
    if (!cmd_obj || !dst_tex || snap_idx >= kFiSnapCount) return;
    id<MTLTexture> comp_tex = fg_composed_tex[snap_idx];
    id<MTLTexture> mid_tex = fg_mid_tex[snap_idx];
    id<MTLBuffer> cut_buf = fg_scene_cut_flag[snap_idx];
    if (!comp_tex || (use_cut_mid && (!mid_tex || !cut_buf))) return;
    const u32 dw = static_cast<u32>(dst_tex.width);
    const u32 dh = static_cast<u32>(dst_tex.height);
    if (dw == 0u || dh == 0u) return;

#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            auto [r_gpu, r_cpu] = scheduler.AllocateInline4(sizeof(rect_ndc), 16u);
            if (!r_cpu) return;
            std::memcpy(r_cpu, rect_ndc.data(), sizeof(rect_ndc));

            MTL4RenderPassDescriptor* crp = [[MTL4RenderPassDescriptor alloc] init];
            crp.colorAttachments[0].texture = dst_tex;
            crp.colorAttachments[0].loadAction = MTLLoadActionClear;
            crp.colorAttachments[0].clearColor =
                MTLClearColorMake(bg_color[0], bg_color[1], bg_color[2], bg_color[3]);
            crp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> enc =
                [(id<MTL4CommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:crp];
            if (enc) {
                [enc barrierAfterQueueStages:(MTLStageFragment | MTLStageDispatch)
                                beforeStages:MTLStageFragment
                           visibilityOptions:MTL4VisibilityOptionDevice];
                [enc setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                             static_cast<double>(dh), 0.0, 1.0}];
                [enc setScissorRect:MTLScissorRect{0, 0, dw, dh}];
                id<MTL4ArgumentTable> tv =
                    (id<MTL4ArgumentTable>)scheduler.PresentVsArgTable();
                id<MTL4ArgumentTable> tf =
                    (id<MTL4ArgumentTable>)scheduler.PresentFsArgTable();
                [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                [tv setAddress:r_gpu atIndex:0];
                if (use_cut_mid) {
                    [enc setRenderPipelineState:fg_copy_cut_pso];
                    [tf setTexture:mid_tex.gpuResourceID atIndex:0];
                    [tf setTexture:comp_tex.gpuResourceID atIndex:1];
                    [tf setAddress:cut_buf.gpuAddress atIndex:0];
                } else {
                    [enc setRenderPipelineState:fg_copy_pso];
                    [tf setTexture:comp_tex.gpuResourceID atIndex:0];
                }
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                // No trailing queue barrier: drawable.texture is handed directly to display scanout
                // via signalDrawable and is never read by any subsequent GPU pass.
                [enc endEncoding];
            }
        }
        return;
    }
#endif
    (void)scheduler;
    MTLRenderPassDescriptor* crp = [MTLRenderPassDescriptor renderPassDescriptor];
    crp.colorAttachments[0].texture = dst_tex;
    crp.colorAttachments[0].loadAction = MTLLoadActionClear;
    crp.colorAttachments[0].clearColor =
        MTLClearColorMake(bg_color[0], bg_color[1], bg_color[2], bg_color[3]);
    crp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc =
        [(id<MTLCommandBuffer>)cmd_obj renderCommandEncoderWithDescriptor:crp];
    if (enc) {
        [enc setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                     static_cast<double>(dh), 0.0, 1.0}];
        [enc setScissorRect:MTLScissorRect{0, 0, dw, dh}];
        [enc setVertexBytes:rect_ndc.data() length:sizeof(rect_ndc) atIndex:0];
        if (use_cut_mid) {
            [enc setRenderPipelineState:fg_copy_cut_pso];
            [enc setFragmentTexture:mid_tex atIndex:0];
            [enc setFragmentTexture:comp_tex atIndex:1];
            [enc setFragmentBuffer:cut_buf offset:0 atIndex:0];
        } else {
            [enc setRenderPipelineState:fg_copy_pso];
            [enc setFragmentTexture:comp_tex atIndex:0];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        [enc endEncoding];
    }
}

void PresentEnhancer::OnAsyncDisplayTick(double /*observed_display_hz*/) {
#if RB_HAS_METAL4_SDK
    if (!async_pacer_enabled.load(std::memory_order_acquire) ||
        async_paused.load(std::memory_order_acquire)) {
        return;
    }

    std::unique_lock<std::mutex> tick_lk(async_tick_mutex, std::try_to_lock);
    if (!tick_lk.owns_lock()) {
        return;
    }

    if (!async_pacer_enabled.load(std::memory_order_acquire) ||
        async_paused.load(std::memory_order_acquire)) {
        return;
    }

    if (@available(iOS 26.0, *)) {
        if (async_latest_seq.load(std::memory_order_acquire) == 0u || !fi_ready_event) {
            return;
        }
        id<MTL4CommandQueue> pq4 = (id<MTL4CommandQueue>)instance.GetPresentQueue4();
        if (!pq4 || !async_vs_arg_table || !async_fs_arg_table || !async_rect_buf ||
            !fg_copy_pso || !fg_copy_cut_pso) {
            return;
        }

        // Ready-gate: ONLY inspect snapshots whose CB1 offscreen pass has ALREADY completed on q4.
        // Never acquire a CAMetalLayer drawable for an unfinished q4 snapshot, or PresentThread
        // would stack all 3 drawables behind [pq4 waitForEvent:fi_ready_event] and stall.
        const u64 ready_gpu_val = fi_ready_event.signaledValue;

        CAMetalLayer* layer = nil;
        AsyncFiSnapshot snap_to_show{};
        bool show_mid = false;
        bool has_work = false;
        bool will_finish_snap = false;
        id<MTLTexture> comp_tex = nil;
        id<MTLTexture> mid_tex = nil;
        id<MTLBuffer> cut_buf = nil;

        {
            std::lock_guard<std::mutex> slk(async_snap_mutex);
            layer = async_layer;
            if (!layer) {
                return;
            }

            AsyncFiSnapshot next_ready{};
            AsyncFiSnapshot newest_ready{};
            for (u32 i = 0; i < kFiSnapCount; ++i) {
                const auto& s = async_snaps[i];
                if (s.seq > 0u && s.ready_val > 0u && s.ready_val <= ready_gpu_val) {
                    if (s.seq > newest_ready.seq) {
                        newest_ready = s;
                    }
                    if (s.seq > last_completed_async_seq &&
                        (next_ready.seq == 0u || s.seq < next_ready.seq)) {
                        next_ready = s;
                    }
                }
            }

            if (active_async_phase == 1u && active_async_snap.seq > 0u) {
                const u32 ticks_per_phase =
                    (active_async_snap.target_hz >= 100u && active_async_snap.frame_step >= 2u)
                        ? 2u
                        : 1u;
                const bool newer_ready = (newest_ready.seq > active_async_snap.seq);
                ++active_async_phase_ticks;
                if (active_async_phase_ticks < ticks_per_phase && !newer_ready) {
                    return;
                }
                snap_to_show = active_async_snap;
                show_mid = false;
                will_finish_snap = true;
                has_work = true;
            } else if (newest_ready.seq > last_completed_async_seq) {
                // Consume GPU-completed snapshots in strict FIFO order (K -> K+1 -> K+2) so 1-2
                // frames of offscreen buffering on q4 never drop an intermediate snapshot and
                // starve the next VSync; jump to newest_ready only on startup/reset or genuine
                // >= 3-frame backlog to keep display latency bounded.
                const u64 backlog =
                    (last_completed_async_seq > 0u)
                        ? (newest_ready.seq - last_completed_async_seq)
                        : 0u;
                const AsyncFiSnapshot chosen =
                    (last_completed_async_seq == 0u || backlog >= 3u || next_ready.seq == 0u)
                        ? newest_ready
                        : next_ready;
                active_async_snap = chosen;
                pacer_in_use_slot = static_cast<int>(chosen.snap_idx);
                active_async_phase_ticks = 0u;
                snap_to_show = chosen;
                if (chosen.do_interp) {
                    show_mid = true;
                    will_finish_snap = false;
                } else {
                    show_mid = false;
                    will_finish_snap = true;
                }
                has_work = true;
            } else {
                pacer_in_use_slot = -1;
                return;
            }

            const u32 idx = snap_to_show.snap_idx;
            comp_tex = (idx < kFiSnapCount) ? fg_composed_tex[idx] : nil;
            mid_tex = (idx < kFiSnapCount) ? fg_mid_tex[idx] : nil;
            cut_buf = (idx < kFiSnapCount) ? fg_scene_cut_flag[idx] : nil;
            if (!comp_tex || (show_mid && (!mid_tex || !cut_buf))) {
                if (will_finish_snap) {
                    last_completed_async_seq = snap_to_show.seq;
                    active_async_phase = 0u;
                    active_async_snap = {};
                    pacer_in_use_slot = -1;
                }
                return;
            }
        }

        if (!has_work || !layer) {
            return;
        }

        const auto nd_start = std::chrono::steady_clock::now();
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        const u64 nd_ns = static_cast<u64>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() - nd_start)
                .count());
        instance.Metrics().async_nd_ns.fetch_add(nd_ns, std::memory_order_relaxed);
        instance.Metrics().async_nd_count.fetch_add(1, std::memory_order_relaxed);

        if (!drawable || !drawable.texture) {
            return;
        }
        if (!async_pacer_enabled.load(std::memory_order_acquire) ||
            async_paused.load(std::memory_order_acquire)) {
            return;
        }

        const u32 dw = static_cast<u32>(drawable.texture.width);
        const u32 dh = static_cast<u32>(drawable.texture.height);
        if (dw == 0u || dh == 0u ||
            ((dw > dh) != (snap_to_show.surf_w > snap_to_show.surf_h) &&
             dw != dh && snap_to_show.surf_w != snap_to_show.surf_h)) {
            std::lock_guard<std::mutex> slk(async_snap_mutex);
            last_completed_async_seq = snap_to_show.seq;
            active_async_phase = 0u;
            active_async_snap = {};
            pacer_in_use_slot = -1;
            return;
        }

        const u32 slot = async_slot_cursor++ % kAsyncPresentSlots;
        const u64 prev_ptick = async_slot_ticks[slot];
        if (prev_ptick > 0u && async_present_event &&
            async_present_event.signaledValue < prev_ptick) {
            [async_present_event waitUntilSignaledValue:prev_ptick timeoutMS:500];
        }
        id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)async_allocators[slot];
        id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)async_cmdbufs[slot];
        if (!alloc || !cb) {
            return;
        }
        u8* rect_base = static_cast<u8*>(async_rect_buf.contents);
        if (!rect_base) {
            return;
        }
        const u32 rect_off = slot * 256u;
        std::memcpy(rect_base + rect_off, snap_to_show.rect_ndc.data(),
                    sizeof(snap_to_show.rect_ndc));

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        cb.label = show_mid ? @"AzaharMetal.FG.AsyncMid4" : @"AzaharMetal.FG.AsyncNative4";

        MTL4RenderPassDescriptor* crp = (MTL4RenderPassDescriptor*)async_rpd;
        if (!crp) {
            return;
        }
        const auto& rn = snap_to_show.rect_ndc;
        const bool covers_full =
            std::fabs(rn[0] + 1.0f) < 1e-4f && std::fabs(rn[1] + 1.0f) < 1e-4f &&
            std::fabs(rn[2] - 2.0f) < 1e-4f && std::fabs(rn[3] - 2.0f) < 1e-4f;
        crp.colorAttachments[0].texture = drawable.texture;
        crp.colorAttachments[0].loadAction =
            covers_full ? MTLLoadActionDontCare : MTLLoadActionClear;
        crp.colorAttachments[0].clearColor = MTLClearColorMake(
            snap_to_show.bg_color[0], snap_to_show.bg_color[1],
            snap_to_show.bg_color[2], snap_to_show.bg_color[3]);
        crp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:crp];
        if (enc) {
            [enc setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                         static_cast<double>(dh), 0.0, 1.0}];
            [enc setScissorRect:MTLScissorRect{0, 0, dw, dh}];
            id<MTL4ArgumentTable> tv = (id<MTL4ArgumentTable>)async_vs_arg_table;
            id<MTL4ArgumentTable> tf = (id<MTL4ArgumentTable>)async_fs_arg_table;
            [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
            [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
            [tv setAddress:(async_rect_buf.gpuAddress + rect_off) atIndex:0];
            if (show_mid) {
                [enc setRenderPipelineState:fg_copy_cut_pso];
                [tf setTexture:mid_tex.gpuResourceID atIndex:0];
                [tf setTexture:comp_tex.gpuResourceID atIndex:1];
                [tf setAddress:cut_buf.gpuAddress atIndex:0];
            } else {
                [enc setRenderPipelineState:fg_copy_pso];
                [tf setTexture:comp_tex.gpuResourceID atIndex:0];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            [enc endEncoding];
        }
        [cb endCommandBuffer];
        instance.CommitResidencyIfNeeded();

        MTL4CommitOptions* err_opts = [[MTL4CommitOptions alloc] init];
        std::shared_ptr<AsyncHandlerState> hstate = async_handler_state;
        const Instance* inst_ptr = &instance;
        hstate->in_flight.fetch_add(1u, std::memory_order_acq_rel);
        [err_opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
            {
                std::lock_guard<std::mutex> hlk(hstate->mutex);
                if (hstate->alive && fb.error) {
                    NSError* err = fb.error;
                    const char* desc =
                        err.localizedDescription ? err.localizedDescription.UTF8String : "unknown";
                    const long code = static_cast<long>(err.code);
                    LOG_ERROR(Render, "Metal 4 async FI present error (code={}): {}", code, desc);
                    if (hstate->error_count.fetch_add(1u, std::memory_order_relaxed) < 16u) {
                        inst_ptr->EmitDiagnostic(
                            "rb-metal",
                            "gpu4_async_fi_error code=" + std::to_string(code) + " desc=" + desc);
                    }
                }
                if (hstate->in_flight.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
                    hstate->cv.notify_all();
                }
            }
        }];

        // Cross-queue wait on fi_ready_event ensures full Metal 4 memory visibility of CB1's
        // writes on q4 before present_queue4 samples comp_tex / mid_tex / cut_buf.
        [pq4 waitForEvent:fi_ready_event value:snap_to_show.ready_val];
        [pq4 waitForDrawable:drawable];
        id<MTL4CommandBuffer> cbs[1] = {cb};
        [pq4 commit:cbs count:1 options:err_opts];
        [pq4 signalDrawable:drawable];
        [drawable present];

        const u32 sidx = snap_to_show.snap_idx;
        const u64 cval = ++fi_consumed_next[sidx];
        if (fi_consumed_event[sidx]) {
            [pq4 signalEvent:fi_consumed_event[sidx] value:cval];
        }
        const u64 ptick = ++async_present_seq;
        if (async_present_event) {
            [pq4 signalEvent:async_present_event value:ptick];
        }
        async_slot_ticks[slot] = ptick;

        // Publish consumed sequence and release pacer_in_use_slot AFTER signaling fi_consumed_event
        // on present_queue4 so q4 can never wait on an unqueued signal value.
        {
            std::lock_guard<std::mutex> slk(async_snap_mutex);
            fi_consumed_seq[sidx] = cval;
            if (will_finish_snap) {
                last_completed_async_seq = snap_to_show.seq;
                active_async_phase = 0u;
                active_async_snap = {};
                pacer_in_use_slot = -1;
            } else {
                active_async_phase = 1u;
                active_async_phase_ticks = 0u;
            }
        }

        instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
        if (show_mid) {
            instance.Metrics().interpolated_frames.fetch_add(1, std::memory_order_relaxed);
        }
    }
#endif
}

bool PresentEnhancer::ExecuteSplitFiPresent(
    Scheduler& scheduler,
    CAMetalLayer* layer,
    const FiFramePlan& plan,
    bool any_spatial_active,
    const std::array<bool, 3>& spatial_active_slots,
    const std::function<void(id, id<MTLTexture>, u32, u32)>& encode_compose,
    u32 surf_w,
    u32 surf_h,
    u32 fi_box_w,
    u32 fi_box_h,
    const std::array<float, 4>& fi_rect_ndc,
    const std::array<float, 4>& bg_color,
    LiveDebugLogger& live_debug,
    u64& out_source_read_ptick,
    double& drawable_wait_ms) {
    out_source_read_ptick = 0u;
    if (!plan.run_fi || !layer || !fg_composed_tex[0] || !fg_interpolator) {
        return false;
    }

    const bool is_m4 = instance.IsMetal4Active();
    const u32 curr = fg_slot;
    const u32 prev = curr ^ 1u;

    // Decoupled Metal 4 async path:
    //   - q4 runs ONLY CB1 (Spatial + Compose + Luma/OpticalFlow + MetalFX FI) into a 4-slot
    //     snapshot ring and signals fi_ready_event (ZERO nextDrawable calls on EmuThread, ZERO
    //     waitForDrawable stalls on q4).
    //   - Dedicated high-QoS 120 Hz CADisplayLink pacer submits Mid then crisp Native onto
    //     present_queue4 (1 single drawable per 8.33 ms VSync, ready-gated on fi_ready_event).
    const bool use_async_m4 =
        is_m4 && fg_uses_metal4 && (instance.GetPresentQueue4() != nil) &&
        (fg_composed_tex[kFiSnapCount - 1u] != nil) && EnsureAsyncPresentResources();
    if (use_async_m4) {
        u32 snap_idx = 0u;
        u64 wait_consumed_val = 0u;
        u64 prev_fi_done_val = 0u;
        {
            std::lock_guard<std::mutex> slk(async_snap_mutex);
            async_layer = layer;
            // 3-pass snapshot slot selection avoiding cross-queue waitForEvent stalls:
            //   1. Prefer a slot already GPU-consumed by present_queue4 AND fi_queue4 AND
            //      already displayed (zero wait and preserves every unshown FIFO snapshot).
            //   2. Otherwise pick an already GPU-consumed slot with the oldest seq (zero wait).
            //   3. Fallback to the oldest in-flight slot != pacer_in_use_slot (shortest wait).
            int pass1_idx = -1;
            int pass2_idx = -1;
            u64 pass2_min_seq = ~u64{0};
            int pass3_idx = -1;
            u64 pass3_min_seq = ~u64{0};
            const u32 start = fi_snap_cursor % kFiSnapCount;
            for (u32 attempt = 0; attempt < kFiSnapCount; ++attempt) {
                const u32 cand = (start + attempt) % kFiSnapCount;
                if (static_cast<int>(cand) == pacer_in_use_slot) {
                    continue;
                }
                const u64 cseq = fi_consumed_seq[cand];
                const bool present_done =
                    (cseq == 0u) || !fi_consumed_event[cand] ||
                    (fi_consumed_event[cand].signaledValue >= cseq);
                const u64 fseq = snap_fi_done_val[cand];
                const bool fi_done =
                    (fseq == 0u) || !fi_ready_event || (fi_ready_event.signaledValue >= fseq);
                const bool gpu_consumed = present_done && fi_done;
                const u64 snap_seq = async_snaps[cand].seq;
                const bool already_displayed =
                    (snap_seq == 0u) || (snap_seq <= last_completed_async_seq);
                if (gpu_consumed && already_displayed) {
                    pass1_idx = static_cast<int>(cand);
                    break;
                }
                if (gpu_consumed && (pass2_idx < 0 || snap_seq < pass2_min_seq)) {
                    pass2_idx = static_cast<int>(cand);
                    pass2_min_seq = snap_seq;
                }
                if (pass3_idx < 0 || snap_seq < pass3_min_seq) {
                    pass3_idx = static_cast<int>(cand);
                    pass3_min_seq = snap_seq;
                }
            }
            if (pass1_idx >= 0) {
                snap_idx = static_cast<u32>(pass1_idx);
            } else if (pass2_idx >= 0) {
                snap_idx = static_cast<u32>(pass2_idx);
            } else if (pass3_idx >= 0) {
                snap_idx = static_cast<u32>(pass3_idx);
            }
            fi_snap_cursor = (snap_idx + 1u) % kFiSnapCount;
            async_snaps[snap_idx] = AsyncFiSnapshot{};
            wait_consumed_val = fi_consumed_seq[snap_idx];
            prev_fi_done_val = snap_fi_done_val[snap_idx];
        }

        const u64 ready_val = fi_ready_seq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        id<MTLTexture> target_comp = fg_composed_tex[snap_idx];
        bool submitted_fi_q = false;
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4CommandQueue> fq4 = (id<MTL4CommandQueue>)instance.GetFiQueue4();
            if (fq4 && fi_compose_event && fi_cs_arg_table && fi_inline_buf &&
                fi_allocators[0] && fi_cmdbufs[0]) {
                const u64 compose_val =
                    fi_compose_seq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
                out_source_read_ptick = scheduler.SubmitFiOffscreen4(
                    [&](id cmd_obj) {
                        if (any_spatial_active) {
                            EncodeSpatial(cmd_obj, true, spatial_active_slots);
                        }
                        if (encode_compose) {
                            encode_compose(cmd_obj, target_comp, fi_box_w, fi_box_h);
                        }
                    },
                    fi_consumed_event[snap_idx], wait_consumed_val, fi_compose_event, compose_val,
                    @"AzaharMetal.FG.Compose4", fi_ready_event, prev_fi_done_val,
                    /*is_3ds_commit=*/true);
                if (out_source_read_ptick > 0u) {
                    const u32 fi_slot = fi_cmd_cursor++ % kFiSnapCount;
                    const u64 prev_slot_tick = fi_slot_ready_ticks[fi_slot];
                    if (prev_slot_tick > 0u && fi_ready_event &&
                        fi_ready_event.signaledValue < prev_slot_tick) {
                        [fi_ready_event waitUntilSignaledValue:prev_slot_tick timeoutMS:500];
                    }
                    id<MTL4CommandAllocator> falloc =
                        (id<MTL4CommandAllocator>)fi_allocators[fi_slot];
                    id<MTL4CommandBuffer> fcb = (id<MTL4CommandBuffer>)fi_cmdbufs[fi_slot];
                    u8* fi_in_base = static_cast<u8*>(fi_inline_buf.contents);
                    if (falloc && fcb && fi_in_base) {
                        const u32 fi_in_off = fi_slot * 256u;
                        [falloc reset];
                        [fcb beginCommandBufferWithAllocator:falloc];
                        fcb.label = @"AzaharMetal.FG.FlowInterp4";
                        ClearDepthOnce(fcb, true);
                        EncodeFlowAndInterpolate(
                            scheduler, fcb, true, curr, prev, snap_idx, plan, fi_cs_arg_table,
                            fi_inline_buf.gpuAddress + fi_in_off, fi_in_base + fi_in_off);
                        [fcb endCommandBuffer];
                        instance.CommitResidencyIfNeeded();

                        MTL4CommitOptions* fi_opts = [[MTL4CommitOptions alloc] init];
                        std::shared_ptr<AsyncHandlerState> hstate = async_handler_state;
                        const Instance* inst_ptr = &instance;
                        hstate->in_flight.fetch_add(1u, std::memory_order_acq_rel);
                        [fi_opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                            {
                                std::lock_guard<std::mutex> hlk(hstate->mutex);
                                if (hstate->alive) {
                                    if (fb.error) {
                                        NSError* err = fb.error;
                                        const char* desc = err.localizedDescription
                                                               ? err.localizedDescription.UTF8String
                                                               : "unknown";
                                        const long code = static_cast<long>(err.code);
                                        LOG_ERROR(Render,
                                                  "Metal 4 fi_queue4 error (code={}): {}", code,
                                                  desc);
                                        if (hstate->error_count.fetch_add(
                                                1u, std::memory_order_relaxed) < 16u) {
                                            inst_ptr->EmitDiagnostic(
                                                "rb-metal",
                                                "gpu4_fi_queue_error code=" +
                                                    std::to_string(code) + " desc=" + desc);
                                        }
                                    }
                                    const CFTimeInterval start = fb.GPUStartTime;
                                    const CFTimeInterval end = fb.GPUEndTime;
                                    if (end > start && start > 0.0) {
                                        inst_ptr->Metrics().RecordGpuInterval(
                                            start, end, /*is_3ds_commit=*/false);
                                    }
                                }
                                if (hstate->in_flight.fetch_sub(1u, std::memory_order_acq_rel) ==
                                    1u) {
                                    hstate->cv.notify_all();
                                }
                            }
                        }];

                        [fq4 waitForEvent:fi_compose_event value:compose_val];
                        if (wait_consumed_val > 0u && fi_consumed_event[snap_idx] &&
                            fi_consumed_event[snap_idx].signaledValue < wait_consumed_val) {
                            [fq4 waitForEvent:fi_consumed_event[snap_idx] value:wait_consumed_val];
                        }
                        id<MTL4CommandBuffer> fcbs[1] = {fcb};
                        [fq4 commit:fcbs count:1 options:fi_opts];
                        [fq4 signalEvent:fi_ready_event value:ready_val];
                        fi_slot_ready_ticks[fi_slot] = ready_val;
                        submitted_fi_q = true;
                    }
                }
            }
        }
#endif
        if (!submitted_fi_q && out_source_read_ptick == 0u) {
            out_source_read_ptick = scheduler.SubmitFiOffscreen4(
                [&](id cmd_obj) {
                    if (any_spatial_active) {
                        EncodeSpatial(cmd_obj, true, spatial_active_slots);
                    }
                    if (encode_compose) {
                        encode_compose(cmd_obj, target_comp, fi_box_w, fi_box_h);
                    }
                    ClearDepthOnce(cmd_obj, true);
                    EncodeFlowAndInterpolate(scheduler, cmd_obj, true, curr, prev, snap_idx, plan);
                },
                fi_consumed_event[snap_idx], wait_consumed_val, fi_ready_event, ready_val,
                @"AzaharMetal.FG.Offscreen4", fi_ready_event, prev_fi_done_val,
                /*is_3ds_commit=*/false);
            submitted_fi_q = (out_source_read_ptick > 0u);
        }

        if (submitted_fi_q) {
            const u64 seq = ++async_publish_seq;
            {
                std::lock_guard<std::mutex> slk(async_snap_mutex);
                snap_fi_done_val[snap_idx] = ready_val;
                AsyncFiSnapshot snap{};
                snap.seq = seq;
                snap.ready_val = ready_val;
                snap.snap_idx = snap_idx;
                snap.surf_w = surf_w;
                snap.surf_h = surf_h;
                snap.frame_step = plan.frame_step;
                snap.target_hz = fi_target_hz;
                snap.do_interp = plan.do_interp;
                snap.rect_ndc = fi_rect_ndc;
                snap.bg_color = bg_color;
                async_snaps[snap_idx] = snap;
                async_latest_seq.store(seq, std::memory_order_release);
            }
            StartOrUpdateAsyncPacer(fi_target_hz);
            async_pacer_enabled.store(true, std::memory_order_release);
            instance.Metrics().fi_active.store(plan.do_interp, std::memory_order_relaxed);
            last_unique_fi_active = plan.do_interp;
            UpdateStatus(live_debug, plan.do_interp ? "active_metal4_async" : "warming_up");
        }

        fg_has_prev = true;
        fg_slot ^= 1u;
        return true;
    }

    // Synchronous 3-CB fallback (Metal 3 or if present_queue4 is unavailable).
    if (async_pacer_enabled.load(std::memory_order_acquire)) {
        PauseAsyncPacerAndDrain();
    }
    constexpr u32 kSyncSnapIdx = 0u;

    scheduler.PresentSubBuffer(
        nil,
        [&](id cmd_obj) {
            if (any_spatial_active) {
                EncodeSpatial(cmd_obj, is_m4, spatial_active_slots);
            }
            if (encode_compose) {
                encode_compose(cmd_obj, fg_composed_tex[kSyncSnapIdx], fi_box_w, fi_box_h);
            }
            ClearDepthOnce(cmd_obj, is_m4);
            EncodeFlowAndInterpolate(scheduler, cmd_obj, is_m4, curr, prev, kSyncSnapIdx, plan);
        },
        0.0, @"AzaharMetal.FG.Offscreen");
    if (is_m4) {
        out_source_read_ptick = scheduler.LastPresentTick4();
    }

    auto encode_copy = [&](id cmd_obj, id<MTLTexture> dst_tex, bool use_cut_mid) {
        EncodeCopyPass(scheduler, cmd_obj, is_m4, dst_tex, kSyncSnapIdx, use_cut_mid, fi_rect_ndc,
                       bg_color);
    };

    const auto d1_start = std::chrono::steady_clock::now();
    id<CAMetalDrawable> drawable1 = [layer nextDrawable];
    drawable_wait_ms +=
        std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - d1_start)
            .count();
    if (!drawable1 || !drawable1.texture) {
        UpdateStatus(live_debug, "bypass:drawable_busy");
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
    } else if (plan.do_interp) {
        scheduler.PresentSubBuffer(
            drawable1,
            [&](id cmd_obj) { encode_copy(cmd_obj, drawable1.texture, true); },
            0.0, @"AzaharMetal.FG.Mid");

        const auto d2_start = std::chrono::steady_clock::now();
        id<CAMetalDrawable> drawable2 = [layer nextDrawable];
        drawable_wait_ms +=
            std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - d2_start)
                .count();
        if (drawable2 && drawable2.texture) {
            scheduler.PresentSubBuffer(
                drawable2,
                [&](id cmd_obj) { encode_copy(cmd_obj, drawable2.texture, false); },
                plan.min_duration_s, @"AzaharMetal.FG.Native");
            instance.Metrics().presented_frames.fetch_add(2, std::memory_order_relaxed);
            instance.Metrics().interpolated_frames.fetch_add(1, std::memory_order_relaxed);
            instance.Metrics().fi_active.store(true, std::memory_order_relaxed);
            last_unique_fi_active = true;
            UpdateStatus(live_debug, plan.status);
        } else {
            instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
            instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
            last_unique_fi_active = false;
            UpdateStatus(live_debug, "bypass:drawable_busy");
        }
    } else {
        scheduler.PresentSubBuffer(
            drawable1,
            [&](id cmd_obj) { encode_copy(cmd_obj, drawable1.texture, false); },
            0.0, @"AzaharMetal.FG.Warmup");
        instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        UpdateStatus(live_debug, "warming_up");
    }

    fg_has_prev = true;
    fg_slot ^= 1u;
    return true;
}

} // namespace Metal
