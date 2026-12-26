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
    u32 flags;
};

struct AzaharFGUpsampleParams {
    u32 mv_w, mv_h;
    u32 bx4, by4;
    u32 bx8, by8;
    u32 flags, pad1;
};

struct AzaharFGInterpUniforms {
    float phase[4];     // { t, 1.0 - t, t - 0.5, 0.0 }
    float inv_sizes[4]; // { 1/mv_w, 1/mv_h, 1/surf_w, 1/surf_h }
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
            rel_tex(fg_motion_tex[i]);
            rel_tex(fg_conf_tex[i]);
            rel_buf(fg_scene_cut_flag[i]);
            fi_consumed_event[i] = nil;
        }
        for (int i = 0; i < 2; ++i) {
            rel_tex(fg_luma4[i]);
            rel_tex(fg_luma16[i]);
        }
        rel_tex(fg_fwd_mv_tex);
        rel_tex(fg_bwd_mv_tex);
        rel_buf(fg_coarse_mv);
        rel_buf(fg_coarse_smooth);
        rel_buf(fg_global_mv);
        rel_buf(fg_fine_mv);
        rel_buf(fg_bwd_mv);
        rel_buf(fg_fine4_mv);
        rel_buf(fg_bwd4_mv);
        rel_buf(fg_mid_packed);
        rel_buf(fg_cut_counter);
        rel_buf(async_rect_buf);
        async_pacer = nil;
        async_layer = nil;
        fi_ready_event = nil;
        async_present_event = nil;
        async_vs_arg_table = nil;
        async_fs_arg_table = nil;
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
        fi_adaptive_2x = false;
        fi_rate_samples = 0u;
        fi_heavy_windows = 0u;
        fi_light_windows = 0u;
        fi_rate_last_gpu_ns = 0u;
        fi_rate_last_gf = 0u;
        fi_rate_dt_sum_s = 0.0;
        fi_rate_nom_sum_s = 0.0;
    }
    fi_mode = clamped_mode;
    fi_target_hz = clamped_target;
    max_display_hz = clamped_max;
    if (async_pacer) {
        [(RBAzaharMetalDisplayPacer*)async_pacer updateTargetHz:clamped_target];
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
        active_async_planned_ticks = 2u;
        active_async_mid_skip = 0u;
        last_completed_async_seq = 0u;
    }
    {
        std::lock_guard<std::mutex> slk(async_snap_mutex);
        for (u32 i = 0; i < kFiSnapCount; ++i) {
            async_snaps[i] = AsyncFiSnapshot{};
        }
        pacer_in_use_slot = -1;
        pacer_in_use_prev_slot = -1;
        last_published_snap_idx = -1;
        async_layer = nil;
        async_latest_seq.store(0u, std::memory_order_release);
    }
    WaitAsyncPresentIdle();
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
            async_rect_buf && fi_consumed_event[0] && async_allocators[0] && async_cmdbufs[0]) {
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
            if (ok) {
                MTL4ArgumentTableDescriptor* vdesc = [[MTL4ArgumentTableDescriptor alloc] init];
                vdesc.maxBufferBindCount = 1;
                vdesc.maxTextureBindCount = 0;
                vdesc.maxSamplerStateBindCount = 0;
                NSError* verr = nil;
                async_vs_arg_table = [dev newArgumentTableWithDescriptor:vdesc error:&verr];

                MTL4ArgumentTableDescriptor* desc = [[MTL4ArgumentTableDescriptor alloc] init];
                desc.maxBufferBindCount = 4;
                desc.maxTextureBindCount = 6;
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
                if (!async_vs_arg_table || !async_fs_arg_table || !async_rect_buf) {
                    ok = false;
                }
            }
            if (!ok) {
                fi_ready_event = nil;
                async_present_event = nil;
                async_vs_arg_table = nil;
                async_fs_arg_table = nil;
                async_rect_buf = nil;
                for (u32 i = 0; i < kFiSnapCount; ++i) fi_consumed_event[i] = nil;
                for (u32 i = 0; i < kAsyncPresentSlots; ++i) {
                    async_allocators[i] = nil;
                    async_cmdbufs[i] = nil;
                }
                return false;
            }
            instance.RegisterAllocation(async_rect_buf);
            fi_ready_seq.store(0u, std::memory_order_relaxed);
            fi_consumed_seq.fill(0u);
            fi_consumed_next.fill(0u);
            async_slot_ticks.fill(0u);
            async_present_seq = 0u;
            async_slot_cursor = 0u;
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
    fi_adaptive_2x = false;
    fi_rate_samples = 0u;
    fi_heavy_windows = 0u;
    fi_light_windows = 0u;
    fi_rate_last_gpu_ns = 0u;
    fi_rate_last_gf = 0u;
    fi_rate_dt_sum_s = 0.0;
    fi_rate_nom_sum_s = 0.0;
}

void PresentEnhancer::OnResume() noexcept {
    async_paused.store(false, std::memory_order_release);
}

void PresentEnhancer::OnSurfaceChanged() noexcept {
    PauseAsyncPacerAndDrain();
    fg_reset_next = true;
    fg_has_prev = false;
    fg_last_native_time_s = 0.0;
    fi_adaptive_2x = false;
    fi_rate_samples = 0u;
    fi_heavy_windows = 0u;
    fi_light_windows = 0u;
    fi_rate_last_gpu_ns = 0u;
    fi_rate_last_gf = 0u;
    fi_rate_dt_sum_s = 0.0;
    fi_rate_nom_sum_s = 0.0;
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
// Full-Resolution t-space Bidirectional YCoCg Optical Flow Frame Interpolation
// ============================================================================

bool PresentEnhancer::EnsureFiPipelines() {
    auto all_ok = [&]() {
        return fg_copy_pso != nil && fg_interp_pso != nil &&
               fg_luma_pso != nil && fg_coarse_pso != nil &&
               fg_coarse_smooth_pso != nil && fg_fine_pso != nil &&
               fg_refine4_pso != nil && fg_upsample_pso != nil &&
               fg_splat_mid_pso != nil && fg_resolve_mid_pso != nil;
    };
    if (fg_pipelines_init) {
        return all_ok();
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
                fg_interp_pso = make_r4(@"azahar_fg_copy_vert", @"azahar_fg_interp_frag");
                fg_luma_pso = make_c4(@"azahar_fg_luma_pyramid");
                fg_coarse_pso = make_c4(@"azahar_fg_block_match_coarse");
                fg_coarse_smooth_pso = make_c4(@"azahar_fg_coarse_smooth");
                fg_fine_pso = make_c4(@"azahar_fg_block_match_fine");
                fg_refine4_pso = make_c4(@"azahar_fg_refine_4x4");
                fg_upsample_pso = make_c4(@"azahar_fg_upsample_mv");
                fg_splat_mid_pso = make_c4(@"azahar_fg_splat_mid");
                fg_resolve_mid_pso = make_c4(@"azahar_fg_resolve_mid");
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
            fg_interp_pso = make_r3(@"azahar_fg_copy_vert", @"azahar_fg_interp_frag");
            fg_luma_pso = make_c3(@"azahar_fg_luma_pyramid");
            fg_coarse_pso = make_c3(@"azahar_fg_block_match_coarse");
            fg_coarse_smooth_pso = make_c3(@"azahar_fg_coarse_smooth");
            fg_fine_pso = make_c3(@"azahar_fg_block_match_fine");
            fg_refine4_pso = make_c3(@"azahar_fg_refine_4x4");
            fg_upsample_pso = make_c3(@"azahar_fg_upsample_mv");
            fg_splat_mid_pso = make_c3(@"azahar_fg_splat_mid");
            fg_resolve_mid_pso = make_c3(@"azahar_fg_resolve_mid");
        }
    }

    return all_ok();
}

void PresentEnhancer::ReleaseFiResources(Scheduler& scheduler) {
    bool has_ring = false;
    for (u32 i = 0; i < kFiSnapCount; ++i) {
        if (fg_composed_tex[i] != nil || fg_motion_tex[i] != nil ||
            fg_conf_tex[i] != nil || fg_scene_cut_flag[i] != nil ||
            fi_consumed_event[i] != nil) {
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
        fi_ready_event != nil || async_present_event != nil ||
        async_vs_arg_table != nil || async_fs_arg_table != nil || async_rect_buf != nil ||
        fg_fwd_mv_tex != nil || fg_bwd_mv_tex != nil ||
        fg_luma4[0] != nil || fg_luma4[1] != nil ||
        fg_luma16[0] != nil || fg_luma16[1] != nil ||
        fg_coarse_mv != nil || fg_coarse_smooth != nil || fg_global_mv != nil ||
        fg_fine_mv != nil || fg_bwd_mv != nil || fg_fine4_mv != nil ||
        fg_bwd4_mv != nil || fg_mid_packed != nil || fg_cut_counter != nil;
    if (!has_any) {
        instance.Metrics().fi_active.store(false, std::memory_order_relaxed);
        last_unique_fi_active = false;
        return;
    }

    StopAsyncPacer();
    scheduler.Finish();
    @autoreleasepool {
        bool need_commit = false;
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
            rel_tex(fg_motion_tex[i]);
            rel_tex(fg_conf_tex[i]);
            rel_buf(fg_scene_cut_flag[i]);
            fi_consumed_event[i] = nil;
        }
        for (int i = 0; i < 2; ++i) {
            rel_tex(fg_luma4[i]);
            rel_tex(fg_luma16[i]);
        }
        rel_tex(fg_fwd_mv_tex);
        rel_tex(fg_bwd_mv_tex);
        rel_buf(fg_coarse_mv);
        rel_buf(fg_coarse_smooth);
        rel_buf(fg_global_mv);
        rel_buf(fg_fine_mv);
        rel_buf(fg_bwd_mv);
        rel_buf(fg_fine4_mv);
        rel_buf(fg_bwd4_mv);
        rel_buf(fg_mid_packed);
        rel_buf(fg_cut_counter);
        rel_buf(async_rect_buf);
        fi_ready_event = nil;
        async_present_event = nil;
        async_vs_arg_table = nil;
        async_fs_arg_table = nil;
        async_layer = nil;
        for (u32 i = 0; i < kAsyncPresentSlots; ++i) {
            async_cmdbufs[i] = nil;
            async_allocators[i] = nil;
        }
        if (need_commit) {
            instance.CommitResidencyIfNeeded();
        }
    }
    fi_ready_seq.store(0u, std::memory_order_relaxed);
    fi_consumed_seq.fill(0u);
    fi_consumed_next.fill(0u);
    async_slot_ticks.fill(0u);
    async_present_seq = 0u;
    async_slot_cursor = 0u;
    fi_snap_cursor = 0u;
    async_publish_seq = 0u;
    last_published_snap_idx = -1;
    pacer_in_use_slot = -1;
    pacer_in_use_prev_slot = -1;
    active_async_planned_ticks = 2u;
    active_async_mid_skip = 0u;
    fi_adaptive_2x = false;
    fi_rate_samples = 0u;
    fi_heavy_windows = 0u;
    fi_light_windows = 0u;
    fi_rate_last_gpu_ns = 0u;
    fi_rate_last_gf = 0u;
    fi_rate_dt_sum_s = 0.0;
    fi_rate_nom_sum_s = 0.0;
    async_latest_seq.store(0u, std::memory_order_relaxed);
    fg_box_x = fg_box_y = 0;
    fg_w = fg_h = 0;
    fg_mv_w = fg_mv_h = fg_l16_w = fg_l16_h = 0;
    fg_coarse_bx = fg_coarse_by = fg_fine_bx = fg_fine_by = 0;
    fg_fine4_bx = fg_fine4_by = 0;
    fg_has_prev = false;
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
    if (fg_composed_tex[0] && fg_w == surf_w && fg_h == surf_h && fg_uses_metal4 == want_m4) {
        return true;
    }

    ReleaseFiResources(scheduler);

    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev) {
            return false;
        }

        // Cap the flow grid at 320px preserving aspect ratio to cut ALU/RANSAC/DRAM cost ~3.7x
        // while keeping full-resolution Retina synthesis sharp.
        constexpr u32 kMaxFlowDim = 320u;
        u32 mv_w = std::max<u32>(surf_w / 4u, 16u);
        u32 mv_h = std::max<u32>(surf_h / 4u, 16u);
        const u32 mv_max = std::max<u32>(mv_w, mv_h);
        if (mv_max > kMaxFlowDim) {
            mv_w = std::max<u32>(16u, (mv_w * kMaxFlowDim + mv_max / 2u) / mv_max);
            mv_h = std::max<u32>(16u, (mv_h * kMaxFlowDim + mv_max / 2u) / mv_max);
        }
        const u32 l16_w = std::max<u32>(mv_w / 4u, 8u);
        const u32 l16_h = std::max<u32>(mv_h / 4u, 8u);
        const u32 coarse_bx = (l16_w + 7u) / 8u;
        const u32 coarse_by = (l16_h + 7u) / 8u;
        const u32 fine_bx = (mv_w + 7u) / 8u;
        const u32 fine_by = (mv_h + 7u) / 8u;
        const u32 fine4_bx = (mv_w + 3u) / 4u;
        const u32 fine4_by = (mv_h + 3u) / 4u;

        // Keep fg_composed_tex strictly RenderTarget | ShaderRead (never ShaderWrite) so Apple
        // Silicon preserves Lossless Color Compression (LCC) on full-res native anchor frames.
        const MTLTextureUsage native_u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        const MTLTextureUsage rw_u = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

        // 5-slot snapshot ring for Metal 4 decoupled presentation; 2 slots on Metal 3 sync
        // fallback so prev and curr anchors never alias.
        const u32 ring_slots =
            (want_m4 && instance.GetPresentQueue4() != nil) ? kFiSnapCount : 2u;
        bool ring_ok = true;
        for (u32 i = 0; i < ring_slots; ++i) {
            fg_composed_tex[i] = MakePrivateTex(
                instance, MTLPixelFormatBGRA8Unorm, surf_w, surf_h, native_u,
                [NSString stringWithFormat:@"AzaharMetal.FG.Composed.%u", i]);
            fg_motion_tex[i] = MakePrivateTex(
                instance, MTLPixelFormatRG16Float, mv_w, mv_h, rw_u,
                [NSString stringWithFormat:@"AzaharMetal.FG.Motion.%u", i]);
            fg_conf_tex[i] = MakePrivateTex(
                instance, MTLPixelFormatRGBA8Unorm, mv_w, mv_h, rw_u,
                [NSString stringWithFormat:@"AzaharMetal.FG.Conf.%u", i]);
            fg_scene_cut_flag[i] =
                [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];
            if (!fg_composed_tex[i] || !fg_motion_tex[i] || !fg_conf_tex[i] ||
                !fg_scene_cut_flag[i]) {
                ring_ok = false;
                break;
            }
            instance.RegisterAllocation(fg_scene_cut_flag[i]);
        }
        for (int i = 0; i < 2; ++i) {
            fg_luma4[i] = MakePrivateTex(
                instance, MTLPixelFormatRGBA8Unorm, mv_w, mv_h, rw_u,
                i == 0 ? @"AzaharMetal.FG.Luma4.0" : @"AzaharMetal.FG.Luma4.1");
            fg_luma16[i] = MakePrivateTex(
                instance, MTLPixelFormatRGBA8Unorm, l16_w, l16_h, rw_u,
                i == 0 ? @"AzaharMetal.FG.Luma16.0" : @"AzaharMetal.FG.Luma16.1");
        }
        fg_fwd_mv_tex = MakePrivateTex(instance, MTLPixelFormatRG16Float, mv_w, mv_h, rw_u,
                                       @"AzaharMetal.FG.FwdMV");
        fg_bwd_mv_tex = MakePrivateTex(instance, MTLPixelFormatRG16Float, mv_w, mv_h, rw_u,
                                       @"AzaharMetal.FG.BwdMV");

        auto make_buf = [&](size_t bytes) -> id<MTLBuffer> {
            id<MTLBuffer> b = [dev newBufferWithLength:std::max<size_t>(bytes, 16u)
                                               options:MTLResourceStorageModePrivate];
            if (b) instance.RegisterAllocation(b);
            return b;
        };
        fg_coarse_mv = make_buf(size_t(coarse_bx) * coarse_by * 16u);
        fg_coarse_smooth = make_buf(size_t(coarse_bx) * coarse_by * 8u);
        fg_global_mv = make_buf(16u);
        fg_fine_mv = make_buf(size_t(fine_bx) * fine_by * 8u);
        fg_bwd_mv = make_buf(size_t(fine_bx) * fine_by * 8u);
        fg_fine4_mv = make_buf(size_t(fine4_bx) * fine4_by * 8u);
        fg_bwd4_mv = make_buf(size_t(fine4_bx) * fine4_by * 8u);
        fg_mid_packed = make_buf(size_t(mv_w) * mv_h * 4u);
        fg_cut_counter = make_buf(16u);

        if (!ring_ok || !fg_luma4[0] || !fg_luma4[1] || !fg_luma16[0] || !fg_luma16[1] ||
            !fg_fwd_mv_tex || !fg_bwd_mv_tex ||
            !fg_coarse_mv || !fg_coarse_smooth || !fg_global_mv ||
            !fg_fine_mv || !fg_bwd_mv || !fg_fine4_mv || !fg_bwd4_mv ||
            !fg_mid_packed || !fg_cut_counter) {
            ReleaseFiResources(scheduler);
            return false;
        }

        fg_uses_metal4 = want_m4;
        fg_w = surf_w;
        fg_h = surf_h;
        fg_mv_w = mv_w;
        fg_mv_h = mv_h;
        fg_l16_w = l16_w;
        fg_l16_h = l16_h;
        fg_coarse_bx = coarse_bx;
        fg_coarse_by = coarse_by;
        fg_fine_bx = fine_bx;
        fg_fine_by = fine_by;
        fg_fine4_bx = fine4_bx;
        fg_fine4_by = fine4_by;
        fg_has_prev = false;
        fg_reset_next = true;
        fg_slot = 0;
        last_published_snap_idx = -1;
        return true;
    }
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
        if (fg_composed_tex[0] || async_pacer) {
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
    if (!instance.GetDevice()) {
        if (async_pacer_enabled.load(std::memory_order_acquire)) {
            PauseAsyncPacerAndDrain();
        }
        plan.status = "init_failed";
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

    // Adaptive 2x (60 FPS) pacing for GPU-bound 30 FPS titles so present_queue4 synthesis
    // stops contending with q4 at 10x IR while keeping light 30 FPS and 60 FPS titles at 120 FPS.
    if (fi_target_hz >= 100u && frame_step >= 2u && steady_dt) {
        const u64 cur_gpu_ns = instance.Metrics().gpu_time_ns.load(std::memory_order_relaxed);
        const u64 cur_gf = instance.Metrics().guest_frames.load(std::memory_order_relaxed);
        if (fi_rate_last_gf == 0u || cur_gpu_ns < fi_rate_last_gpu_ns ||
            cur_gf < fi_rate_last_gf) {
            fi_rate_last_gpu_ns = cur_gpu_ns;
            fi_rate_last_gf = cur_gf;
            fi_rate_samples = 0u;
            fi_rate_dt_sum_s = 0.0;
            fi_rate_nom_sum_s = 0.0;
        } else {
            fi_rate_dt_sum_s += dt_s;
            fi_rate_nom_sum_s += plan.nom_dt_s;
            if (++fi_rate_samples >= 15u) {
                const u64 d_gf = cur_gf - fi_rate_last_gf;
                const u64 d_gpu_ns = cur_gpu_ns - fi_rate_last_gpu_ns;
                const double gpu_ms_sf = (d_gf > 0u)
                                             ? (static_cast<double>(d_gpu_ns) / 1e6 /
                                                static_cast<double>(d_gf))
                                             : 0.0;
                const bool heavy = (gpu_ms_sf > 13.5) ||
                                   (fi_rate_dt_sum_s > fi_rate_nom_sum_s * 1.06);
                const bool light = (gpu_ms_sf > 0.0 && gpu_ms_sf < 10.5) &&
                                   (fi_rate_dt_sum_s <= fi_rate_nom_sum_s * 1.02);
                if (heavy) {
                    fi_light_windows = 0u;
                    if (++fi_heavy_windows >= 2u) {
                        fi_adaptive_2x = true;
                    }
                } else if (light) {
                    fi_heavy_windows = 0u;
                    if (++fi_light_windows >= 6u) {
                        fi_adaptive_2x = false;
                    }
                } else {
                    fi_heavy_windows = 0u;
                    fi_light_windows = 0u;
                }
                fi_rate_last_gpu_ns = cur_gpu_ns;
                fi_rate_last_gf = cur_gf;
                fi_rate_samples = 0u;
                fi_rate_dt_sum_s = 0.0;
                fi_rate_nom_sum_s = 0.0;
            }
        }
    } else if (frame_step == 1u) {
        fi_adaptive_2x = false;
        fi_rate_samples = 0u;
        fi_heavy_windows = 0u;
        fi_light_windows = 0u;
        fi_rate_last_gpu_ns = 0u;
        fi_rate_last_gf = 0u;
        fi_rate_dt_sum_s = 0.0;
        fi_rate_nom_sum_s = 0.0;
    }
    return plan;
}

void PresentEnhancer::EncodeFlowAndInterpolate(Scheduler& scheduler,
                                               id cmd_obj,
                                               bool is_m4,
                                               u32 curr,
                                               u32 prev,
                                               u32 snap_idx,
                                               const FiFramePlan& plan) {
    if (!cmd_obj || snap_idx >= kFiSnapCount) return;
    id<MTLTexture> comp_tex = fg_composed_tex[snap_idx];
    id<MTLTexture> motion_tex = fg_motion_tex[snap_idx];
    id<MTLTexture> conf_tex = fg_conf_tex[snap_idx];
    id<MTLBuffer> cut_buf = fg_scene_cut_flag[snap_idx];
    if (!comp_tex || !motion_tex || !conf_tex || !cut_buf) return;

    const AzaharFGMatchParams coarse_p = {
        fg_l16_w, fg_l16_h, fg_coarse_bx, fg_coarse_by, 0u, 0u, 1u, 0u};
    const AzaharFGMatchParams fine_p = {
        fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by, fg_coarse_bx, fg_coarse_by, 4u, 0u};
    const AzaharFGMatchParams bwd_fine_p = {
        fg_mv_w, fg_mv_h, fg_fine_bx, fg_fine_by, fg_coarse_bx, fg_coarse_by, 4u, 3u};
    const AzaharFGMatchParams refine4_p = {
        fg_mv_w, fg_mv_h, fg_fine4_bx, fg_fine4_by, fg_fine_bx, fg_fine_by, 2u, 0u};
    const AzaharFGMatchParams bwd_ref4_p = {
        fg_mv_w, fg_mv_h, fg_fine4_bx, fg_fine4_by, fg_fine_bx, fg_fine_by, 2u, 1u};
    const AzaharFGUpsampleParams up_fwd_p = {
        fg_mv_w, fg_mv_h, fg_fine4_bx, fg_fine4_by, fg_fine_bx, fg_fine_by, 0u, 0u};
    const AzaharFGUpsampleParams up_bwd_p = {
        fg_mv_w, fg_mv_h, fg_fine4_bx, fg_fine4_by, fg_fine_bx, fg_fine_by, 1u, 0u};
    const size_t mid_packed_bytes = size_t(fg_mv_w) * size_t(fg_mv_h) * 4u;
    const MTLSize luma_groups = MTLSizeMake((fg_mv_w + 15u) / 16u, (fg_mv_h + 15u) / 16u, 1u);

#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cmd_obj;
            id<MTL4ComputeCommandEncoder> enc = [cb4 computeCommandEncoder];
            if (enc) {
                enc.label = @"AzaharMetal.FG.OpticalFlow4";
                [enc barrierAfterQueueStages:(MTLStageFragment | MTLStageDispatch)
                                beforeStages:(MTLStageDispatch | MTLStageBlit)
                           visibilityOptions:MTL4VisibilityOptionDevice];
                id<MTL4ArgumentTable> tc = (id<MTL4ArgumentTable>)scheduler.PresentCsArgTable();
                [enc setArgumentTable:tc];

                // Step 1: 1/4 & 1/16 shadow-lifted YCoCg feature pyramid
                [enc setComputePipelineState:fg_luma_pso];
                [tc setTexture:comp_tex.gpuResourceID atIndex:0];
                [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                [tc setTexture:fg_luma16[curr].gpuResourceID atIndex:2];
                [enc dispatchThreadgroups:luma_groups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                if (plan.do_interp) {
                    auto [u_gpu, u_cpu] = scheduler.AllocateInline4(512u, 16u);
                    if (u_cpu) {
                        u8* pbase = static_cast<u8*>(u_cpu);
                        std::memcpy(pbase + 0,   &coarse_p,   sizeof(coarse_p));
                        std::memcpy(pbase + 64,  &fine_p,     sizeof(fine_p));
                        std::memcpy(pbase + 128, &bwd_fine_p, sizeof(bwd_fine_p));
                        std::memcpy(pbase + 192, &refine4_p,  sizeof(refine4_p));
                        std::memcpy(pbase + 256, &bwd_ref4_p, sizeof(bwd_ref4_p));
                        std::memcpy(pbase + 320, &up_fwd_p,   sizeof(up_fwd_p));
                        std::memcpy(pbase + 384, &up_bwd_p,   sizeof(up_bwd_p));

                        [enc fillBuffer:fg_cut_counter range:NSMakeRange(0, 16) value:0];
                        [enc fillBuffer:fg_mid_packed range:NSMakeRange(0, mid_packed_bytes) value:0];
                        [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 2: Coarse 1/16 YCoCg search [-16,+16] x [-8,+8]
                        [enc setComputePipelineState:fg_coarse_pso];
                        [tc setTexture:fg_luma16[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma16[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 0) atIndex:0];
                        [tc setAddress:fg_coarse_mv.gpuAddress atIndex:1];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_coarse_bx, fg_coarse_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 2b: RANSAC global pan mode + 3x3 confidence-aware coarse VMF
                        [enc setComputePipelineState:fg_coarse_smooth_pso];
                        [tc setAddress:(u_gpu + 0) atIndex:0];
                        [tc setAddress:fg_coarse_mv.gpuAddress atIndex:1];
                        [tc setAddress:fg_coarse_smooth.gpuAddress atIndex:2];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:3];
                        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                            threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 3a+3b: Concurrent forward & backward 8x8 YCoCg refinement
                        [enc setComputePipelineState:fg_fine_pso];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 64) atIndex:0];
                        [tc setAddress:fg_coarse_smooth.gpuAddress atIndex:1];
                        [tc setAddress:fg_fine_mv.gpuAddress atIndex:2];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:3];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:4];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 128) atIndex:0];
                        [tc setAddress:fg_coarse_smooth.gpuAddress atIndex:1];
                        [tc setAddress:fg_bwd_mv.gpuAddress atIndex:2];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:3];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:4];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 4a+4b: Concurrent forward & backward 4x4 sub-pixel refinement
                        [enc setComputePipelineState:fg_refine4_pso];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 192) atIndex:0];
                        [tc setAddress:fg_fine_mv.gpuAddress atIndex:1];
                        [tc setAddress:fg_fine4_mv.gpuAddress atIndex:2];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:3];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_fine4_bx, fg_fine4_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];

                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                        [tc setAddress:(u_gpu + 256) atIndex:0];
                        [tc setAddress:fg_bwd_mv.gpuAddress atIndex:1];
                        [tc setAddress:fg_bwd4_mv.gpuAddress atIndex:2];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:3];
                        [enc dispatchThreadgroups:MTLSizeMake(fg_fine4_bx, fg_fine4_by, 1)
                            threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 5a+5b: Concurrent forward & backward 3x3 VMF + edge-preserving upsample
                        [enc setComputePipelineState:fg_upsample_pso];
                        [tc setAddress:fg_fine4_mv.gpuAddress atIndex:0];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:1];
                        [tc setAddress:cut_buf.gpuAddress atIndex:2];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:3];
                        [tc setAddress:(u_gpu + 320) atIndex:4];
                        [tc setTexture:fg_fwd_mv_tex.gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:1];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:2];
                        [enc dispatchThreadgroups:luma_groups
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                        [tc setAddress:fg_bwd4_mv.gpuAddress atIndex:0];
                        [tc setAddress:fg_cut_counter.gpuAddress atIndex:1];
                        [tc setAddress:cut_buf.gpuAddress atIndex:2];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:3];
                        [tc setAddress:(u_gpu + 384) atIndex:4];
                        [tc setTexture:fg_bwd_mv_tex.gpuResourceID atIndex:0];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:1];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:2];
                        [enc dispatchThreadgroups:luma_groups
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 6: Midpoint (t=0.5) forward-backward splatting
                        [enc setComputePipelineState:fg_splat_mid_pso];
                        [tc setAddress:fg_mid_packed.gpuAddress atIndex:0];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:1];
                        [tc setAddress:(u_gpu + 320) atIndex:2];
                        [tc setTexture:fg_fwd_mv_tex.gpuResourceID atIndex:0];
                        [tc setTexture:fg_bwd_mv_tex.gpuResourceID atIndex:1];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:2];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:3];
                        [enc dispatchThreadgroups:luma_groups
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        [enc barrierAfterEncoderStages:MTLStageDispatch
                                   beforeEncoderStages:MTLStageDispatch
                                     visibilityOptions:MTL4VisibilityOptionDevice];

                        // Step 7: Resolve midpoint flow + 4-channel disocclusion/confidence map
                        [enc setComputePipelineState:fg_resolve_mid_pso];
                        [tc setAddress:fg_mid_packed.gpuAddress atIndex:0];
                        [tc setAddress:fg_global_mv.gpuAddress atIndex:1];
                        [tc setAddress:(u_gpu + 320) atIndex:2];
                        [tc setTexture:motion_tex.gpuResourceID atIndex:0];
                        [tc setTexture:conf_tex.gpuResourceID atIndex:1];
                        [tc setTexture:fg_fwd_mv_tex.gpuResourceID atIndex:2];
                        [tc setTexture:fg_bwd_mv_tex.gpuResourceID atIndex:3];
                        [tc setTexture:fg_luma4[curr].gpuResourceID atIndex:4];
                        [tc setTexture:fg_luma4[prev].gpuResourceID atIndex:5];
                        [enc dispatchThreadgroups:luma_groups
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    }
                    fg_reset_next = false;
                }
                [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                      beforeQueueStages:MTLStageAll
                      visibilityOptions:MTL4VisibilityOptionDevice];
                [enc endEncoding];
            }
        }
        return;
    }
#endif

    // Metal 3 path
    id<MTLCommandBuffer> cb3 = (id<MTLCommandBuffer>)cmd_obj;
    if (plan.do_interp) {
        id<MTLBlitCommandEncoder> blit = [cb3 blitCommandEncoder];
        [blit fillBuffer:fg_cut_counter range:NSMakeRange(0, 16) value:0];
        [blit fillBuffer:fg_mid_packed range:NSMakeRange(0, mid_packed_bytes) value:0];
        [blit endEncoding];
    }

    id<MTLComputeCommandEncoder> enc = [cb3 computeCommandEncoder];
    if (!enc) return;

    [enc setComputePipelineState:fg_luma_pso];
    [enc setTexture:comp_tex atIndex:0];
    [enc setTexture:fg_luma4[curr] atIndex:1];
    [enc setTexture:fg_luma16[curr] atIndex:2];
    [enc dispatchThreadgroups:luma_groups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    if (plan.do_interp) {
        [enc setComputePipelineState:fg_coarse_pso];
        [enc setTexture:fg_luma16[curr] atIndex:0];
        [enc setTexture:fg_luma16[prev] atIndex:1];
        [enc setBytes:&coarse_p length:sizeof(coarse_p) atIndex:0];
        [enc setBuffer:fg_coarse_mv offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(fg_coarse_bx, fg_coarse_by, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];

        [enc setComputePipelineState:fg_coarse_smooth_pso];
        [enc setBytes:&coarse_p length:sizeof(coarse_p) atIndex:0];
        [enc setBuffer:fg_coarse_mv offset:0 atIndex:1];
        [enc setBuffer:fg_coarse_smooth offset:0 atIndex:2];
        [enc setBuffer:fg_global_mv offset:0 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];

        [enc setComputePipelineState:fg_fine_pso];
        [enc setTexture:fg_luma4[curr] atIndex:0];
        [enc setTexture:fg_luma4[prev] atIndex:1];
        [enc setBytes:&fine_p length:sizeof(fine_p) atIndex:0];
        [enc setBuffer:fg_coarse_smooth offset:0 atIndex:1];
        [enc setBuffer:fg_fine_mv offset:0 atIndex:2];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:3];
        [enc setBuffer:fg_global_mv offset:0 atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        [enc setTexture:fg_luma4[prev] atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setBytes:&bwd_fine_p length:sizeof(bwd_fine_p) atIndex:0];
        [enc setBuffer:fg_coarse_smooth offset:0 atIndex:1];
        [enc setBuffer:fg_bwd_mv offset:0 atIndex:2];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:3];
        [enc setBuffer:fg_global_mv offset:0 atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(fg_fine_bx, fg_fine_by, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        [enc setComputePipelineState:fg_refine4_pso];
        [enc setTexture:fg_luma4[curr] atIndex:0];
        [enc setTexture:fg_luma4[prev] atIndex:1];
        [enc setBytes:&refine4_p length:sizeof(refine4_p) atIndex:0];
        [enc setBuffer:fg_fine_mv offset:0 atIndex:1];
        [enc setBuffer:fg_fine4_mv offset:0 atIndex:2];
        [enc setBuffer:fg_global_mv offset:0 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(fg_fine4_bx, fg_fine4_by, 1)
            threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];

        [enc setTexture:fg_luma4[prev] atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setBytes:&bwd_ref4_p length:sizeof(bwd_ref4_p) atIndex:0];
        [enc setBuffer:fg_bwd_mv offset:0 atIndex:1];
        [enc setBuffer:fg_bwd4_mv offset:0 atIndex:2];
        [enc setBuffer:fg_global_mv offset:0 atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(fg_fine4_bx, fg_fine4_by, 1)
            threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];

        [enc setComputePipelineState:fg_upsample_pso];
        [enc setBuffer:fg_fine4_mv offset:0 atIndex:0];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:1];
        [enc setBuffer:cut_buf offset:0 atIndex:2];
        [enc setBuffer:fg_global_mv offset:0 atIndex:3];
        [enc setBytes:&up_fwd_p length:sizeof(up_fwd_p) atIndex:4];
        [enc setTexture:fg_fwd_mv_tex atIndex:0];
        [enc setTexture:fg_luma4[curr] atIndex:1];
        [enc setTexture:fg_luma4[prev] atIndex:2];
        [enc dispatchThreadgroups:luma_groups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [enc setBuffer:fg_bwd4_mv offset:0 atIndex:0];
        [enc setBuffer:fg_cut_counter offset:0 atIndex:1];
        [enc setBuffer:cut_buf offset:0 atIndex:2];
        [enc setBuffer:fg_global_mv offset:0 atIndex:3];
        [enc setBytes:&up_bwd_p length:sizeof(up_bwd_p) atIndex:4];
        [enc setTexture:fg_bwd_mv_tex atIndex:0];
        [enc setTexture:fg_luma4[prev] atIndex:1];
        [enc setTexture:fg_luma4[curr] atIndex:2];
        [enc dispatchThreadgroups:luma_groups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [enc setComputePipelineState:fg_splat_mid_pso];
        [enc setBuffer:fg_mid_packed offset:0 atIndex:0];
        [enc setBuffer:fg_global_mv offset:0 atIndex:1];
        [enc setBytes:&up_fwd_p length:sizeof(up_fwd_p) atIndex:2];
        [enc setTexture:fg_fwd_mv_tex atIndex:0];
        [enc setTexture:fg_bwd_mv_tex atIndex:1];
        [enc setTexture:fg_luma4[curr] atIndex:2];
        [enc setTexture:fg_luma4[prev] atIndex:3];
        [enc dispatchThreadgroups:luma_groups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [enc setComputePipelineState:fg_resolve_mid_pso];
        [enc setBuffer:fg_mid_packed offset:0 atIndex:0];
        [enc setBuffer:fg_global_mv offset:0 atIndex:1];
        [enc setBytes:&up_fwd_p length:sizeof(up_fwd_p) atIndex:2];
        [enc setTexture:motion_tex atIndex:0];
        [enc setTexture:conf_tex atIndex:1];
        [enc setTexture:fg_fwd_mv_tex atIndex:2];
        [enc setTexture:fg_bwd_mv_tex atIndex:3];
        [enc setTexture:fg_luma4[curr] atIndex:4];
        [enc setTexture:fg_luma4[prev] atIndex:5];
        [enc dispatchThreadgroups:luma_groups threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        fg_reset_next = false;
    }
    [enc endEncoding];
}

void PresentEnhancer::EncodeCopyPass(Scheduler& scheduler,
                                     id cmd_obj,
                                     bool is_m4,
                                     id<MTLTexture> dst_tex,
                                     u32 prev_snap_idx,
                                     u32 snap_idx,
                                     bool use_interp,
                                     float phase_t,
                                     const std::array<float, 4>& rect_ndc,
                                     const std::array<float, 4>& bg_color) {
    if (!cmd_obj || !dst_tex || snap_idx >= kFiSnapCount) return;
    id<MTLTexture> comp_tex = fg_composed_tex[snap_idx];
    id<MTLTexture> prev_tex = (prev_snap_idx < kFiSnapCount) ? fg_composed_tex[prev_snap_idx] : nil;
    id<MTLTexture> mv_tex = fg_motion_tex[snap_idx];
    id<MTLTexture> conf_tex = fg_conf_tex[snap_idx];
    id<MTLBuffer> cut_buf = fg_scene_cut_flag[snap_idx];
    if (!comp_tex || (use_interp && (!prev_tex || !mv_tex || !conf_tex || !cut_buf))) return;
    const u32 dw = static_cast<u32>(dst_tex.width);
    const u32 dh = static_cast<u32>(dst_tex.height);
    if (dw == 0u || dh == 0u) return;

    AzaharFGInterpUniforms interp_u{};
    interp_u.phase[0] = phase_t;
    interp_u.phase[1] = 1.0f - phase_t;
    interp_u.phase[2] = phase_t - 0.5f;
    interp_u.phase[3] = 0.0f;
    interp_u.inv_sizes[0] = 1.0f / static_cast<float>(std::max(1u, fg_mv_w));
    interp_u.inv_sizes[1] = 1.0f / static_cast<float>(std::max(1u, fg_mv_h));
    interp_u.inv_sizes[2] = 1.0f / static_cast<float>(std::max(1u, fg_w));
    interp_u.inv_sizes[3] = 1.0f / static_cast<float>(std::max(1u, fg_h));

#if RB_HAS_METAL4_SDK
    if (is_m4) {
        if (@available(iOS 26.0, *)) {
            auto [r_gpu, r_cpu] = scheduler.AllocateInline4(256u, 16u);
            if (!r_cpu) return;
            u8* base = static_cast<u8*>(r_cpu);
            std::memcpy(base + 0, rect_ndc.data(), sizeof(rect_ndc));
            std::memcpy(base + 64, &interp_u, sizeof(interp_u));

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
                if (use_interp) {
                    [enc setRenderPipelineState:fg_interp_pso];
                    [tf setTexture:prev_tex.gpuResourceID atIndex:0];
                    [tf setTexture:comp_tex.gpuResourceID atIndex:1];
                    [tf setTexture:mv_tex.gpuResourceID atIndex:2];
                    [tf setTexture:conf_tex.gpuResourceID atIndex:3];
                    [tf setAddress:(r_gpu + 64u) atIndex:0];
                    [tf setAddress:cut_buf.gpuAddress atIndex:1];
                } else {
                    [enc setRenderPipelineState:fg_copy_pso];
                    [tf setTexture:comp_tex.gpuResourceID atIndex:0];
                }
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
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
        if (use_interp) {
            [enc setRenderPipelineState:fg_interp_pso];
            [enc setFragmentTexture:prev_tex atIndex:0];
            [enc setFragmentTexture:comp_tex atIndex:1];
            [enc setFragmentTexture:mv_tex atIndex:2];
            [enc setFragmentTexture:conf_tex atIndex:3];
            [enc setFragmentBytes:&interp_u length:sizeof(interp_u) atIndex:0];
            [enc setFragmentBuffer:cut_buf offset:0 atIndex:1];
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
            !fg_copy_pso || !fg_interp_pso) {
            return;
        }

        // Backpressure guard: never queue a 3rd drawable on present_queue4 while 2 async
        // presents are still in flight on GPU (prevents nextDrawable stalls & q4 contention).
        if (async_present_seq > 0u && async_present_event &&
            (async_present_seq - async_present_event.signaledValue >= 2u)) {
            return;
        }

        // Ready-gate: ONLY inspect snapshots whose CB1 offscreen pass has ALREADY completed on q4.
        // Never acquire a CAMetalLayer drawable for an unfinished q4 snapshot, or PresentThread
        // would stack all 3 drawables behind [pq4 waitForEvent:fi_ready_event] and stall.
        const u64 ready_gpu_val = fi_ready_event.signaledValue;

        CAMetalLayer* layer = nil;
        AsyncFiSnapshot snap_to_show{};
        u32 phase_k = 0u;
        bool show_interp = false;
        float phase_t = 1.0f;
        bool has_work = false;
        bool will_finish_snap = false;
        id<MTLTexture> comp_tex = nil;
        id<MTLTexture> prev_tex = nil;
        id<MTLTexture> mv_tex = nil;
        id<MTLTexture> conf_tex = nil;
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

            if (active_async_snap.seq > 0u && active_async_phase < active_async_planned_ticks) {
                // In adaptive 2x mode on GPU-bound 30 FPS titles, hold t=0.5 for 1 extra 120 Hz
                // tick (60 FPS cadence) unless a newer snapshot is already GPU-ready.
                if (active_async_mid_skip > 0u && newest_ready.seq <= active_async_snap.seq) {
                    active_async_mid_skip--;
                    return;
                }
                active_async_mid_skip = 0u;
                // If a newer GPU-completed snapshot is already ready while interpolated ticks
                // remain, jump directly to the native frame tick on this VSYNC to bound lag.
                if (newest_ready.seq > active_async_snap.seq &&
                    active_async_phase < active_async_planned_ticks - 1u) {
                    active_async_phase = active_async_planned_ticks - 1u;
                }
                snap_to_show = active_async_snap;
                phase_k = active_async_phase;
                const u32 planned_n = std::max<u32>(1u, active_async_planned_ticks);
                will_finish_snap = (phase_k + 1u >= planned_n);
                show_interp = snap_to_show.do_interp && !will_finish_snap;
                phase_t = will_finish_snap
                              ? 1.0f
                              : (static_cast<float>(phase_k + 1u) / static_cast<float>(planned_n));
                has_work = true;
            } else if (newest_ready.seq > last_completed_async_seq) {
                // Consume GPU-completed snapshots in strict FIFO order (K -> K+1 -> K+2); jump
                // to newest_ready only on startup/reset or genuine >= 3-frame backlog.
                const u64 backlog =
                    (last_completed_async_seq > 0u)
                        ? (newest_ready.seq - last_completed_async_seq)
                        : 0u;
                const AsyncFiSnapshot chosen =
                    (last_completed_async_seq == 0u || backlog >= 3u || next_ready.seq == 0u)
                        ? newest_ready
                        : next_ready;
                const u32 planned_ticks =
                    (!chosen.do_interp)
                        ? 1u
                        : ((chosen.target_hz >= 100u && !chosen.adaptive_2x)
                               ? std::clamp<u32>(chosen.frame_step * 2u, 2u, 4u)
                               : 2u);
                active_async_snap = chosen;
                active_async_planned_ticks = planned_ticks;
                active_async_phase = 0u;
                active_async_mid_skip = 0u;
                pacer_in_use_slot = static_cast<int>(chosen.snap_idx);
                pacer_in_use_prev_slot =
                    chosen.do_interp ? static_cast<int>(chosen.prev_snap_idx) : -1;
                snap_to_show = chosen;
                phase_k = 0u;
                will_finish_snap = (planned_ticks <= 1u);
                show_interp = chosen.do_interp && !will_finish_snap;
                phase_t = will_finish_snap
                              ? 1.0f
                              : (1.0f / static_cast<float>(planned_ticks));
                has_work = true;
            } else {
                pacer_in_use_slot = -1;
                pacer_in_use_prev_slot = -1;
                return;
            }

            const u32 idx = snap_to_show.snap_idx;
            const u32 prev_idx = snap_to_show.prev_snap_idx;
            comp_tex = (idx < kFiSnapCount) ? fg_composed_tex[idx] : nil;
            prev_tex = (prev_idx < kFiSnapCount) ? fg_composed_tex[prev_idx] : nil;
            mv_tex = (idx < kFiSnapCount) ? fg_motion_tex[idx] : nil;
            conf_tex = (idx < kFiSnapCount) ? fg_conf_tex[idx] : nil;
            cut_buf = (idx < kFiSnapCount) ? fg_scene_cut_flag[idx] : nil;
            if (!comp_tex || (show_interp && (!prev_tex || !mv_tex || !conf_tex || !cut_buf))) {
                last_completed_async_seq = snap_to_show.seq;
                active_async_phase = 0u;
                active_async_planned_ticks = 2u;
                active_async_mid_skip = 0u;
                active_async_snap = {};
                pacer_in_use_slot = -1;
                pacer_in_use_prev_slot = -1;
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
            active_async_planned_ticks = 2u;
            active_async_mid_skip = 0u;
            active_async_snap = {};
            pacer_in_use_slot = -1;
            pacer_in_use_prev_slot = -1;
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
        AzaharFGInterpUniforms interp_u{};
        interp_u.phase[0] = phase_t;
        interp_u.phase[1] = 1.0f - phase_t;
        interp_u.phase[2] = phase_t - 0.5f;
        interp_u.phase[3] = 0.0f;
        interp_u.inv_sizes[0] = 1.0f / static_cast<float>(std::max(1u, snap_to_show.mv_w));
        interp_u.inv_sizes[1] = 1.0f / static_cast<float>(std::max(1u, snap_to_show.mv_h));
        interp_u.inv_sizes[2] =
            1.0f / static_cast<float>(std::max<NSUInteger>(1u, comp_tex.width));
        interp_u.inv_sizes[3] =
            1.0f / static_cast<float>(std::max<NSUInteger>(1u, comp_tex.height));
        std::memcpy(rect_base + rect_off + 64u, &interp_u, sizeof(interp_u));

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        cb.label = show_interp ? @"AzaharMetal.FG.AsyncMid4" : @"AzaharMetal.FG.AsyncNative4";

        MTL4RenderPassDescriptor* crp = [[MTL4RenderPassDescriptor alloc] init];
        crp.colorAttachments[0].texture = drawable.texture;
        crp.colorAttachments[0].loadAction = MTLLoadActionClear;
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
            if (show_interp) {
                [enc setRenderPipelineState:fg_interp_pso];
                [tf setTexture:prev_tex.gpuResourceID atIndex:0];
                [tf setTexture:comp_tex.gpuResourceID atIndex:1];
                [tf setTexture:mv_tex.gpuResourceID atIndex:2];
                [tf setTexture:conf_tex.gpuResourceID atIndex:3];
                [tf setAddress:(async_rect_buf.gpuAddress + rect_off + 64u) atIndex:0];
                [tf setAddress:cut_buf.gpuAddress atIndex:1];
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
        // writes on q4 before present_queue4 samples comp_tex / prev_tex / mv_tex / conf_tex.
        [pq4 waitForEvent:fi_ready_event value:snap_to_show.ready_val];
        [pq4 waitForDrawable:drawable];
        id<MTL4CommandBuffer> cbs[1] = {cb};
        [pq4 commit:cbs count:1 options:err_opts];
        [pq4 signalDrawable:drawable];
        [drawable present];

        // Signal consumed events for BOTH curr and prev slots so q4 can never overwrite either
        // texture while present_queue4 is still sampling it.
        const u32 sidx = snap_to_show.snap_idx;
        const u32 prev_sidx = snap_to_show.prev_snap_idx;
        const u64 cval = ++fi_consumed_next[sidx];
        if (fi_consumed_event[sidx]) {
            [pq4 signalEvent:fi_consumed_event[sidx] value:cval];
        }
        const bool sig_prev = show_interp && (prev_sidx < kFiSnapCount) && (prev_sidx != sidx);
        u64 prev_cval = 0u;
        if (sig_prev) {
            prev_cval = ++fi_consumed_next[prev_sidx];
            if (fi_consumed_event[prev_sidx]) {
                [pq4 signalEvent:fi_consumed_event[prev_sidx] value:prev_cval];
            }
        }
        const u64 ptick = ++async_present_seq;
        if (async_present_event) {
            [pq4 signalEvent:async_present_event value:ptick];
        }
        async_slot_ticks[slot] = ptick;

        {
            std::lock_guard<std::mutex> slk(async_snap_mutex);
            fi_consumed_seq[sidx] = cval;
            if (sig_prev) {
                fi_consumed_seq[prev_sidx] = prev_cval;
            }
            if (will_finish_snap) {
                last_completed_async_seq = snap_to_show.seq;
                active_async_phase = 0u;
                active_async_planned_ticks = 2u;
                active_async_mid_skip = 0u;
                active_async_snap = {};
                pacer_in_use_slot = -1;
                pacer_in_use_prev_slot = -1;
            } else {
                active_async_phase = phase_k + 1u;
                active_async_mid_skip =
                    (snap_to_show.adaptive_2x && snap_to_show.target_hz >= 100u &&
                     snap_to_show.frame_step >= 2u)
                        ? 1u
                        : 0u;
            }
        }

        instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
        if (show_interp) {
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
    if (!plan.run_fi || !layer || !fg_composed_tex[0] || !fg_motion_tex[0] || !fg_conf_tex[0]) {
        return false;
    }

    const bool is_m4 = instance.IsMetal4Active();
    const u32 curr = fg_slot;
    const u32 prev = curr ^ 1u;

    // Decoupled Metal 4 async path:
    //   - q4 runs ONLY CB1 (Spatial + Compose + Bidirectional YCoCg Optical Flow) into a 5-slot
    //     snapshot ring and signals fi_ready_event (ZERO nextDrawable calls on EmuThread).
    //   - Dedicated high-QoS 120 Hz CADisplayLink pacer synthesizes full-resolution t-space
    //     Catmull-Rom intermediate frames directly on present_queue4 (1 drawable per 8.33 ms VSync).
    const bool use_async_m4 =
        is_m4 && fg_uses_metal4 && (instance.GetPresentQueue4() != nil) &&
        (fg_composed_tex[kFiSnapCount - 1u] != nil) && EnsureAsyncPresentResources();
    if (use_async_m4) {
        u32 snap_idx = 0u;
        u32 prev_snap_idx = 0u;
        bool effective_do_interp = false;
        u64 wait_consumed_val = 0u;
        {
            std::lock_guard<std::mutex> slk(async_snap_mutex);
            async_layer = layer;

            auto is_protected = [&](u32 cand) -> bool {
                if (static_cast<int>(cand) == pacer_in_use_slot ||
                    static_cast<int>(cand) == pacer_in_use_prev_slot ||
                    static_cast<int>(cand) == last_published_snap_idx) {
                    return true;
                }
                for (u32 j = 0; j < kFiSnapCount; ++j) {
                    const auto& s = async_snaps[j];
                    if (s.seq > 0u && s.seq > last_completed_async_seq) {
                        if (s.snap_idx == cand || (s.do_interp && s.prev_snap_idx == cand)) {
                            return true;
                        }
                    }
                }
                return false;
            };

            int pass1_idx = -1;
            int pass2_idx = -1;
            u64 pass2_min_seq = ~u64{0};
            int pass3_idx = -1;
            u64 pass3_min_seq = ~u64{0};
            const u32 start = fi_snap_cursor % kFiSnapCount;
            for (u32 attempt = 0; attempt < kFiSnapCount; ++attempt) {
                const u32 cand = (start + attempt) % kFiSnapCount;
                if (is_protected(cand)) {
                    continue;
                }
                const u64 cseq = fi_consumed_seq[cand];
                const bool gpu_consumed =
                    (cseq == 0u) || !fi_consumed_event[cand] ||
                    (fi_consumed_event[cand].signaledValue >= cseq);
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
            } else {
                // Extreme fallback: pick any slot != pacer_in_use_slot && != pacer_in_use_prev_slot.
                for (u32 attempt = 0; attempt < kFiSnapCount; ++attempt) {
                    const u32 cand = (start + attempt) % kFiSnapCount;
                    if (static_cast<int>(cand) != pacer_in_use_slot &&
                        static_cast<int>(cand) != pacer_in_use_prev_slot) {
                        snap_idx = cand;
                        break;
                    }
                }
            }
            if (fg_has_prev && last_published_snap_idx >= 0 &&
                last_published_snap_idx < static_cast<int>(kFiSnapCount) &&
                static_cast<u32>(last_published_snap_idx) != snap_idx && plan.do_interp) {
                prev_snap_idx = static_cast<u32>(last_published_snap_idx);
                effective_do_interp = true;
            } else {
                prev_snap_idx = snap_idx;
                effective_do_interp = false;
            }
            fi_snap_cursor = (snap_idx + 1u) % kFiSnapCount;
            async_snaps[snap_idx] = AsyncFiSnapshot{};
            wait_consumed_val = fi_consumed_seq[snap_idx];
        }

        FiFramePlan eff_plan = plan;
        eff_plan.do_interp = effective_do_interp;

        const u64 ready_val = fi_ready_seq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        id<MTLTexture> target_comp = fg_composed_tex[snap_idx];
        out_source_read_ptick = scheduler.SubmitFiOffscreen4(
            [&](id cmd_obj) {
                if (any_spatial_active) {
                    EncodeSpatial(cmd_obj, true, spatial_active_slots);
                }
                if (encode_compose) {
                    encode_compose(cmd_obj, target_comp, fi_box_w, fi_box_h);
                }
                EncodeFlowAndInterpolate(scheduler, cmd_obj, true, curr, prev, snap_idx, eff_plan);
            },
            fi_consumed_event[snap_idx], wait_consumed_val, fi_ready_event, ready_val,
            @"AzaharMetal.FG.Offscreen4");

        if (out_source_read_ptick > 0u) {
            const u64 seq = ++async_publish_seq;
            {
                std::lock_guard<std::mutex> slk(async_snap_mutex);
                AsyncFiSnapshot snap{};
                snap.seq = seq;
                snap.ready_val = ready_val;
                snap.snap_idx = snap_idx;
                snap.prev_snap_idx = prev_snap_idx;
                snap.surf_w = surf_w;
                snap.surf_h = surf_h;
                snap.mv_w = fg_mv_w;
                snap.mv_h = fg_mv_h;
                snap.frame_step = eff_plan.frame_step;
                snap.target_hz = fi_target_hz;
                snap.do_interp = eff_plan.do_interp;
                snap.adaptive_2x =
                    (fi_target_hz >= 100u && eff_plan.frame_step >= 2u && fi_adaptive_2x);
                snap.rect_ndc = fi_rect_ndc;
                snap.bg_color = bg_color;
                async_snaps[snap_idx] = snap;
                last_published_snap_idx = static_cast<int>(snap_idx);
                async_latest_seq.store(seq, std::memory_order_release);
            }
            StartOrUpdateAsyncPacer(fi_target_hz);
            async_pacer_enabled.store(true, std::memory_order_release);
            instance.Metrics().fi_active.store(eff_plan.do_interp, std::memory_order_relaxed);
            last_unique_fi_active = eff_plan.do_interp;
            const bool use_adp_2x =
                (fi_target_hz >= 100u && eff_plan.frame_step >= 2u && fi_adaptive_2x);
            UpdateStatus(live_debug, !eff_plan.do_interp
                                         ? "warming_up"
                                         : (use_adp_2x ? "active_metal4_async_2x"
                                                       : "active_metal4_async"));
        }

        fg_has_prev = true;
        fg_slot ^= 1u;
        return true;
    }

    // Synchronous 3-CB fallback (Metal 3 or if present_queue4 is unavailable).
    if (async_pacer_enabled.load(std::memory_order_acquire)) {
        PauseAsyncPacerAndDrain();
    }
    const u32 sync_snap_idx = curr;
    const u32 sync_prev_idx = prev;

    scheduler.PresentSubBuffer(
        nil,
        [&](id cmd_obj) {
            if (any_spatial_active) {
                EncodeSpatial(cmd_obj, is_m4, spatial_active_slots);
            }
            if (encode_compose) {
                encode_compose(cmd_obj, fg_composed_tex[sync_snap_idx], fi_box_w, fi_box_h);
            }
            EncodeFlowAndInterpolate(scheduler, cmd_obj, is_m4, curr, prev, sync_snap_idx, plan);
        },
        0.0, @"AzaharMetal.FG.Offscreen");
    if (is_m4) {
        out_source_read_ptick = scheduler.LastPresentTick4();
    }

    auto encode_copy = [&](id cmd_obj, id<MTLTexture> dst_tex, bool use_interp, float phase_t) {
        EncodeCopyPass(scheduler, cmd_obj, is_m4, dst_tex, sync_prev_idx, sync_snap_idx,
                       use_interp, phase_t, fi_rect_ndc, bg_color);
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
            [&](id cmd_obj) { encode_copy(cmd_obj, drawable1.texture, true, 0.5f); },
            0.0, @"AzaharMetal.FG.Mid");

        const auto d2_start = std::chrono::steady_clock::now();
        id<CAMetalDrawable> drawable2 = [layer nextDrawable];
        drawable_wait_ms +=
            std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - d2_start)
                .count();
        if (drawable2 && drawable2.texture) {
            scheduler.PresentSubBuffer(
                drawable2,
                [&](id cmd_obj) { encode_copy(cmd_obj, drawable2.texture, false, 1.0f); },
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
            [&](id cmd_obj) { encode_copy(cmd_obj, drawable1.texture, false, 1.0f); },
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
