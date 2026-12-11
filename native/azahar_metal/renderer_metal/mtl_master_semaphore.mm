// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>

#include "common/logging/log.h"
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
    @autoreleasepool {
        shared_event = nil;
    }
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
    std::scoped_lock lock{wait_mutex};
    wait_cv.notify_all();
}

void MasterSemaphore::EncodeSignal(id<MTLCommandBuffer> cmdbuf, u64 tick) {
    if (!cmdbuf) return;
    if (shared_event) {
        [cmdbuf encodeSignalEvent:shared_event value:tick];
    }
    MasterSemaphore* self = this;
    [cmdbuf addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status == MTLCommandBufferStatusError) {
            NSError* err = completed.error;
            LOG_ERROR(Render, "Metal command buffer error (tick={}): {}", tick,
                      err ? err.localizedDescription.UTF8String : "unknown");
        }
        const CFTimeInterval start = completed.GPUStartTime;
        const CFTimeInterval end = completed.GPUEndTime;
        if (end > start && start > 0.0) {
            const u64 gpu_ns = static_cast<u64>((end - start) * 1.0e9);
            self->instance.Metrics().gpu_time_ns.fetch_add(gpu_ns, std::memory_order_relaxed);
            self->instance.Metrics().gpu_cmdbuf_count.fetch_add(1, std::memory_order_relaxed);
        }
        self->NotifyCompleted(tick);
    }];
}

void MasterSemaphore::Wait(u64 tick) {
    if (IsFree(tick)) {
        return;
    }
    Refresh();
    if (IsFree(tick)) {
        return;
    }

    const auto start = std::chrono::steady_clock::now();
    std::unique_lock lock{wait_mutex};
    wait_cv.wait_for(lock, std::chrono::seconds(5), [&] {
        Refresh();
        return IsFree(tick);
    });
    const auto end = std::chrono::steady_clock::now();
    const u64 wait_ns =
        static_cast<u64>(std::chrono::duration_cast<std::chrono::nanoseconds>(end - start).count());
    instance.Metrics().sync_waits.fetch_add(1, std::memory_order_relaxed);
    instance.Metrics().sync_wait_ns.fetch_add(wait_ns, std::memory_order_relaxed);
}

} // namespace Metal
