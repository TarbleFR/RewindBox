// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Timeline semaphore backed by Metal MTLSharedEvent for non-blocking GPU
// resource lifetime tracking and low-overhead synchronization on Apple Silicon.

#pragma once

#include <atomic>
#include <condition_variable>
#include <memory>
#include <mutex>

#include "common/common_types.h"
#include "video_core/renderer_metal/mtl_common.h"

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

    struct HandlerDrainState {
        std::mutex mutex;
        std::condition_variable cv;
        std::atomic<u32> in_flight{0};

        void Release() {
            std::scoped_lock lock{mutex};
            if (in_flight.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                cv.notify_all();
            }
        }
    };

    void Refresh();
    void Wait(u64 tick, WaitReason reason = WaitReason::Other);
    void DrainHandlers();
    [[nodiscard]] std::shared_ptr<HandlerDrainState> AcquireHandlerToken() noexcept {
        drain_state->in_flight.fetch_add(1, std::memory_order_acq_rel);
        return drain_state;
    }

#ifdef __OBJC__
    void EncodeSignal(id<MTLCommandBuffer> cmdbuf, u64 tick);
    id MakeCommitOptions4(u64 tick, bool record_gpu_time = true, bool is_3ds_commit = false,
                          id present_ts_heap = nil, u64 present_ts_freq = 0,
                          std::shared_ptr<std::atomic<bool>> present_ts_busy = {});
    void SignalOnQueue4(id queue4, u64 tick);
    id<MTLSharedEvent> Event() const noexcept { return shared_event; }
#endif

    void NotifyCompleted(u64 tick);

private:
    const Instance& instance;
    std::atomic<u64> current_tick{1};
    std::atomic<u64> gpu_tick{0};
    std::atomic<u32> gpu_error_log_count{0};
    std::shared_ptr<HandlerDrainState> drain_state{std::make_shared<HandlerDrainState>()};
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
