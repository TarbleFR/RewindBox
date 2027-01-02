// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>
#include <string>

#include "common/logging/log.h"
#include "common/scope_exit.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_master_semaphore.h"

namespace Metal {

MasterSemaphore::MasterSemaphore(const Instance& instance_) : instance{instance_} {
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (dev) {
            shared_event = [dev newSharedEvent];
            shared_event.label = @"AzaharMetal.MasterTimeline";
            shared_event.signaledValue = 0;
        }
    }
}

MasterSemaphore::~MasterSemaphore() {
    DrainHandlers();
    @autoreleasepool {
        shared_event = nil;
    }
}

void MasterSemaphore::DrainHandlers() {
    std::unique_lock lock{drain_state->mutex};
    drain_state->cv.wait_for(lock, std::chrono::seconds(2), [&] {
        return drain_state->in_flight.load(std::memory_order_acquire) == 0;
    });
}

void MasterSemaphore::Refresh() {
    if (!shared_event) return;
    const u64 val = shared_event.signaledValue;
    u64 cur = gpu_tick.load(std::memory_order_relaxed);
    while (val > cur && !gpu_tick.compare_exchange_weak(cur, val, std::memory_order_release)) {
    }
}

void MasterSemaphore::NotifyCompleted(u64 tick) {
    u64 cur = gpu_tick.load(std::memory_order_relaxed);
    while (tick > cur && !gpu_tick.compare_exchange_weak(cur, tick, std::memory_order_release)) {
    }
    if (cv_waiters.load(std::memory_order_acquire) > 0) {
        std::scoped_lock lock{wait_mutex};
        wait_cv.notify_all();
    }
}

void MasterSemaphore::EncodeSignal(id<MTLCommandBuffer> cmdbuf, u64 tick) {
    if (!cmdbuf) return;
    if (shared_event) {
        [cmdbuf encodeSignalEvent:shared_event value:tick];
    }
    MasterSemaphore* self = this;
    std::shared_ptr<HandlerDrainState> drain = AcquireHandlerToken();
    [cmdbuf addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status == MTLCommandBufferStatusError) {
            NSError* err = completed.error;
            const char* desc = err ? err.localizedDescription.UTF8String : "unknown";
            const long code = err ? static_cast<long>(err.code) : -1L;
            LOG_ERROR(Render, "Metal command buffer error (tick={}, code={}): {}", tick, code,
                      desc);
            if (self->gpu_error_log_count.fetch_add(1, std::memory_order_relaxed) < 16) {
                self->instance.EmitDiagnostic(
                    "rb-metal", "gpu_cmdbuf_error tick=" + std::to_string(tick) +
                                    " code=" + std::to_string(code) + " desc=" + desc);
            }
        }
        const CFTimeInterval start = completed.GPUStartTime;
        const CFTimeInterval end = completed.GPUEndTime;
        if (end > start && start > 0.0) {
            self->instance.Metrics().RecordGpuInterval(start, end);
        }
        self->NotifyCompleted(tick);
        drain->Release();
    }];
}

id MasterSemaphore::MakeCommitOptions4(u64 tick, bool record_gpu_time, bool is_3ds_commit,
                                       id present_ts_heap, u64 present_ts_freq,
                                       std::shared_ptr<std::atomic<bool>> present_ts_busy) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        MTL4CommitOptions* opts = [[MTL4CommitOptions alloc] init];
        MasterSemaphore* self = this;
        std::shared_ptr<HandlerDrainState> drain = AcquireHandlerToken();
        [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
            if (fb.error) {
                NSError* err = fb.error;
                const char* desc = err.localizedDescription ? err.localizedDescription.UTF8String : "unknown";
                const long code = static_cast<long>(err.code);
                LOG_ERROR(Render, "Metal 4 command buffer error (tick={}, code={}): {}", tick, code,
                          desc);
                if (self->gpu_error_log_count.fetch_add(1, std::memory_order_relaxed) < 16) {
                    self->instance.EmitDiagnostic(
                        "rb-metal", "gpu4_cmdbuf_error tick=" + std::to_string(tick) +
                                        " code=" + std::to_string(code) + " desc=" + desc);
                }
            }
            if (record_gpu_time) {
                const CFTimeInterval start = fb.GPUStartTime;
                const CFTimeInterval end = fb.GPUEndTime;
                if (end > start && start > 0.0) {
                    self->instance.Metrics().RecordGpuInterval(start, end,
                                                               (tick > 0) || is_3ds_commit);
                }
            }
            if (present_ts_heap && present_ts_freq > 0) {
                NSData* tsData = [(id<MTL4CounterHeap>)present_ts_heap
                    resolveCounterRange:NSMakeRange(0, 2)];
                if (tsData && tsData.length >= 2u * sizeof(MTL4TimestampHeapEntry)) {
                    const auto* entries =
                        reinterpret_cast<const MTL4TimestampHeapEntry*>(tsData.bytes);
                    const u64 t0 = entries[0].timestamp;
                    const u64 t1 = entries[1].timestamp;
                    if (t0 != 0 && t1 > t0) {
                        const double dt_ns = static_cast<double>(t1 - t0) *
                                             (1.0e9 / static_cast<double>(present_ts_freq));
                        if (dt_ns > 1.0e4 && dt_ns < 2.0e8) {
                            auto& m = self->instance.Metrics();
                            m.gpu_present_time_ns.fetch_add(static_cast<u64>(dt_ns),
                                                            std::memory_order_relaxed);
                            m.gpu_present_samples.fetch_add(1u, std::memory_order_relaxed);
                        }
                    }
                }
            }
            if (present_ts_busy) {
                present_ts_busy->store(false, std::memory_order_release);
            }
            if (tick > 0) {
                self->NotifyCompleted(tick);
            }
            drain->Release();
        }];
        return opts;
    }
#else
    (void)tick;
    (void)record_gpu_time;
    (void)is_3ds_commit;
    (void)present_ts_heap;
    (void)present_ts_freq;
    (void)present_ts_busy;
#endif
    return nil;
}

void MasterSemaphore::SignalOnQueue4(id queue4, u64 tick) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (queue4 && shared_event && tick > 0) {
            [(id<MTL4CommandQueue>)queue4 signalEvent:shared_event value:tick];
        }
    }
#else
    (void)queue4;
    (void)tick;
#endif
}

void MasterSemaphore::Wait(u64 tick, WaitReason reason) {
    if (IsFree(tick)) {
        return;
    }
    Refresh();
    if (IsFree(tick)) {
        return;
    }

    const auto start = std::chrono::steady_clock::now();
    bool waited_native = false;
    if (shared_event) {
        if (@available(iOS 15.0, *)) {
            [shared_event waitUntilSignaledValue:tick timeoutMS:5000];
            Refresh();
            waited_native = true;
        }
    }
    if (!waited_native) {
        cv_waiters.fetch_add(1, std::memory_order_acq_rel);
        SCOPE_EXIT({ cv_waiters.fetch_sub(1, std::memory_order_acq_rel); });
        std::unique_lock lock{wait_mutex};
        wait_cv.wait_for(lock, std::chrono::seconds(5), [&] {
            Refresh();
            return IsFree(tick);
        });
    }
    const auto end = std::chrono::steady_clock::now();
    const u64 wait_ns =
        static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(end - start).count());
    instance.Metrics().RecordSyncWait(reason, wait_ns);
}

} // namespace Metal
