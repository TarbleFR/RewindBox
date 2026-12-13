// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Metal command buffer scheduler with triple-buffered in-flight pacing,
// zero-overhead command encoding, and timeline semaphore lifetime tracking.

#pragma once

#include <array>
#include <atomic>
#include <functional>
#include <memory>
#include <mutex>

#include "common/common_funcs.h"
#include "common/common_types.h"
#include "video_core/renderer_metal/mtl_master_semaphore.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#endif

namespace Metal {

enum class StateFlags : u32 {
    AllDirty = 0,
    Pipeline = 1 << 0,
    Bindings = 1 << 1,
};
DECLARE_ENUM_FLAG_OPERATORS(StateFlags)

class Instance;

class Scheduler {
public:
    explicit Scheduler(const Instance& instance);
    ~Scheduler();

    Scheduler(const Scheduler&) = delete;
    Scheduler& operator=(const Scheduler&) = delete;

    /// Commits the current command buffer to the GPU without blocking CPU.
    void Flush();

    /// Commits the current command buffer and waits for GPU completion (lightweight: skips
    /// present/handler drain so mid-frame readbacks pay minimal latency).
    void FlushAndWait();

    /// Commits the current command buffer and waits for full GPU & completion-handler drain
    /// (used at teardown, pause/background suspension, surface reset, and memory warnings).
    void Finish();

    /// Waits for any worker activity (no-op in direct low-latency encoding mode).
    void WaitWorker() {}

    /// Waits until the GPU passes the specified timeline tick.
    void Wait(u64 tick);

    /// Limits frames in flight to prevent GPU queue bloat and high input latency.
    void LimitFramesInFlight(u32 max_in_flight = 2);

    /// Registers a hook invoked right before command buffer submission (e.g. EndRendering).
    void RegisterOnSubmit(std::function<void()>&& func) {
        on_submit = std::move(func);
    }

    void MarkStateNonDirty(StateFlags flag) noexcept {
        state |= flag;
    }

    void MakeDirty(StateFlags flag) noexcept {
        state &= ~flag;
    }

    [[nodiscard]] bool IsStateDirty(StateFlags flag) const noexcept {
        return False(state & flag);
    }

    [[nodiscard]] u64 CurrentTick() const noexcept {
        return master_semaphore->CurrentTick();
    }

    [[nodiscard]] u64 LastSubmittedTick() const noexcept {
        return last_submitted_tick;
    }

    [[nodiscard]] bool HasActiveCommandBuffer() const noexcept {
        return active_cmdbuf != nil;
    }

    [[nodiscard]] bool IsFree(u64 tick) const noexcept {
        return master_semaphore->IsFree(tick);
    }

    [[nodiscard]] MasterSemaphore* GetMasterSemaphore() noexcept {
        return master_semaphore.get();
    }

    /// Marks that non-render-pass GPU commands (transfers, copies, uploads, blits, clears)
    /// were encoded into the current uncommitted command buffer.
    void NoteNonPassCommand() noexcept {
        has_pre_pass_commands = true;
    }

    [[nodiscard]] bool HasPrePassCommands() const noexcept {
        return has_pre_pass_commands;
    }

    void SetBackgrounded(bool bg) noexcept {
        backgrounded.store(bg, std::memory_order_release);
    }

    [[nodiscard]] bool IsBackgrounded() const noexcept {
        return backgrounded.load(std::memory_order_acquire);
    }

#ifdef __OBJC__
    /// Returns the active command buffer, allocating a new one lazily if needed.
    id<MTLCommandBuffer> CommandBuffer();

    /// Commits the current command buffer after scheduling drawable presentation.
    void FlushAndPresent(id<CAMetalDrawable> drawable);

    /// Submits a dedicated presentation command buffer ahead of an uncommitted active render
    /// pass (Series 16 Metal native equivalent: keeps the open TBDR pass alive across Present
    /// without storing/reloading 86+ MiB of x10 attachments!).
    /// Caller MUST guarantee `!HasPrePassCommands()` and that no presented texture is attached
    /// to the open render pass.
    void PresentWithoutEndingPass(id<CAMetalDrawable> drawable,
                                  const std::function<void(id<MTLCommandBuffer>)>& encode_present);
#endif

    /// Invokes on_submit (closes open render pass) before blit/compute encoders start.
    void EndActiveRenderPass() {
        if (on_submit) {
            on_submit();
        }
    }

    std::mutex submit_mutex;

private:
    const Instance& instance;
    std::unique_ptr<MasterSemaphore> master_semaphore;
    std::function<void()> on_submit;
    StateFlags state{StateFlags::AllDirty};
    u64 last_submitted_tick{0};
    std::array<u64, 8> frame_ticks{};
    u32 frame_tick_count{0};
    bool has_pre_pass_commands{false};
    std::atomic<bool> backgrounded{false};
    std::atomic<u32> present_error_log_count{0};

#ifdef __OBJC__
    id<MTLCommandBuffer> active_cmdbuf{nil};
    id<MTLCommandBuffer> last_present_cmdbuf{nil};
#else
    void* active_cmdbuf{nullptr};
    void* last_present_cmdbuf{nullptr};
#endif
};

} // namespace Metal
