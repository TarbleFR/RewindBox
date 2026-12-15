// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Timeline semaphore backed by Metal MTLSharedEvent for non-blocking GPU
// resource lifetime tracking and low-overhead synchronization on Apple Silicon.

#pragma once

#include <atomic>
#include <condition_variable>
#include <mutex>

#include "common/common_types.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace Metal {

class Instance;

class MasterSemaphore {
public:
    explicit MasterSemaphore(const Instance& instance);
    ~MasterSemaphore();

    MasterSemaphore(const MasterSemaphore&) = delete;
    MasterSemaphore& operator=(const MasterSemaphore&) = delete;

    [[nodiscard]] u64 CurrentTick() const noexcept {
        return current_tick.load(std::memory_order_acquire);
    }

    [[nodiscard]] u64 KnownGpuTick() const noexcept {
        return gpu_tick.load(std::memory_order_acquire);
    }

    [[nodiscard]] bool IsFree(u64 tick) const noexcept {
        return KnownGpuTick() >= tick;
    }

    u64 NextTick() noexcept {
        return current_tick.fetch_add(1, std::memory_order_acq_rel) + 1;
    }

    void Refresh();
    void Wait(u64 tick);
    void DrainHandlers();
    void BeginExternalHandler() noexcept {
        in_flight_handlers.fetch_add(1, std::memory_order_acq_rel);
    }
    void EndExternalHandler() {
        if (in_flight_handlers.fetch_sub(1, std::memory_order_acq_rel) == 1 &&
            cv_waiters.load(std::memory_order_acquire) > 0) {
            std::scoped_lock lock{wait_mutex};
            wait_cv.notify_all();
        }
    }

#ifdef __OBJC__
    void EncodeSignal(id<MTLCommandBuffer> cmdbuf, u64 tick);
    id MakeCommitOptions4(u64 tick);
    void SignalOnQueue4(id queue4, u64 tick);
    id<MTLSharedEvent> Event() const noexcept { return shared_event; }
#endif

    void NotifyCompleted(u64 tick);

private:
    const Instance& instance;
    std::atomic<u64> current_tick{1};
    std::atomic<u64> gpu_tick{0};
    std::atomic<u32> gpu_error_log_count{0};
    std::atomic<u32> in_flight_handlers{0};
    std::atomic<u32> cv_waiters{0};
    std::mutex wait_mutex;
    std::condition_variable wait_cv;
#ifdef __OBJC__
    id<MTLSharedEvent> shared_event{nil};
#else
    void* shared_event{nullptr};
#endif
};

} // namespace Metal
