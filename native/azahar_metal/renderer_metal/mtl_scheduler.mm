// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <string>

#include "common/logging/log.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

Scheduler::Scheduler(const Instance& instance_)
    : instance{instance_}, master_semaphore{std::make_unique<MasterSemaphore>(instance_)} {}

Scheduler::~Scheduler() {
    Finish();
}

id<MTLCommandBuffer> Scheduler::CommandBuffer() {
    if (backgrounded.load(std::memory_order_acquire)) {
        return nil;
    }
    if (!active_cmdbuf) {
        id<MTLCommandQueue> queue = instance.GetCommandQueue();
        if (queue) {
            // Unretained references are safe because TextureRuntime/StreamBuffer track GPU
            // lifetimes via MasterSemaphore ticks and never free in-use MTL objects early.
            active_cmdbuf = [queue commandBuffer];
            active_cmdbuf.label = @"AzaharMetal.FrameCmdBuf";
        }
    }
    return active_cmdbuf;
}

void Scheduler::Flush() {
    std::scoped_lock lock{submit_mutex};
    EndActiveRenderPass();
    if (!active_cmdbuf) {
        return;
    }
    if (backgrounded.load(std::memory_order_acquire)) {
        active_cmdbuf = nil;
        has_pre_pass_commands = false;
        MakeDirty(StateFlags::AllDirty);
        return;
    }
    @autoreleasepool {
        const u64 tick = master_semaphore->CurrentTick();
        master_semaphore->EncodeSignal(active_cmdbuf, tick);
        [active_cmdbuf commit];
        active_cmdbuf = nil;
        has_pre_pass_commands = false;
        last_submitted_tick = tick;
        master_semaphore->NextTick();
        MakeDirty(StateFlags::AllDirty);
    }
}

void Scheduler::FlushAndPresent(id<CAMetalDrawable> drawable) {
    std::scoped_lock lock{submit_mutex};
    EndActiveRenderPass();
    if (backgrounded.load(std::memory_order_acquire)) {
        active_cmdbuf = nil;
        has_pre_pass_commands = false;
        MakeDirty(StateFlags::AllDirty);
        return;
    }
    @autoreleasepool {
        id<MTLCommandBuffer> cmd = CommandBuffer();
        if (!cmd) {
            return;
        }
        if (drawable) {
            [cmd presentDrawable:drawable];
        }
        const u64 tick = master_semaphore->CurrentTick();
        master_semaphore->EncodeSignal(cmd, tick);
        [cmd commit];
        active_cmdbuf = nil;
        has_pre_pass_commands = false;
        last_submitted_tick = tick;
        master_semaphore->NextTick();
        MakeDirty(StateFlags::AllDirty);
    }
}

void Scheduler::PresentWithoutEndingPass(
    id<CAMetalDrawable> drawable,
    const std::function<void(id<MTLCommandBuffer>)>& encode_present) {
    std::scoped_lock lock{submit_mutex};
    if (backgrounded.load(std::memory_order_acquire)) {
        return;
    }
    @autoreleasepool {
        id<MTLCommandQueue> queue = instance.GetCommandQueue();
        if (!queue) {
            return;
        }
        id<MTLCommandBuffer> present_cmd = [queue commandBuffer];
        if (!present_cmd) {
            return;
        }
        present_cmd.label = @"AzaharMetal.PresentCmdBuf";
        if (encode_present) {
            encode_present(present_cmd);
        }
        if (drawable) {
            [present_cmd presentDrawable:drawable];
        }
        // Track GPU time & error status on the kept-open-pass presentation buffer without
        // signaling MasterSemaphore (which belongs to the still-uncommitted active_cmdbuf).
        // Retain the latest present command buffer so Scheduler::Finish() drains it before
        // teardown or background suspension (eliminating completedHandler use-after-free).
        const Instance* inst = &instance;
        std::atomic<u32>* err_counter = &present_error_log_count;
        MasterSemaphore* sem = master_semaphore.get();
        sem->BeginExternalHandler();
        [present_cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            if (completed.status == MTLCommandBufferStatusError) {
                NSError* err = completed.error;
                const char* desc = err ? err.localizedDescription.UTF8String : "unknown";
                const long code = err ? static_cast<long>(err.code) : -1L;
                LOG_ERROR(Render, "Metal present command buffer error (code={}): {}", code, desc);
                if (err_counter->fetch_add(1, std::memory_order_relaxed) < 16) {
                    inst->EmitDiagnostic("rb-metal",
                                         "gpu_present_error code=" + std::to_string(code) +
                                             " desc=" + desc);
                }
            }
            const CFTimeInterval start = completed.GPUStartTime;
            const CFTimeInterval end = completed.GPUEndTime;
            if (end > start && start > 0.0) {
                const u64 gpu_ns = static_cast<u64>((end - start) * 1.0e9);
                inst->Metrics().gpu_time_ns.fetch_add(gpu_ns, std::memory_order_relaxed);
                inst->Metrics().gpu_cmdbuf_count.fetch_add(1, std::memory_order_relaxed);
            }
            sem->EndExternalHandler();
        }];
        last_present_cmdbuf = present_cmd;
        // Committed ahead of the uncommitted `active_cmdbuf`, so Metal executes this presentation
        // strictly after all already-submitted prior passes and strictly before the kept-open pass.
        [present_cmd commit];
    }
}

void Scheduler::FlushAndWait() {
    u64 wait_tick = 0;
    {
        std::scoped_lock lock{submit_mutex};
        EndActiveRenderPass();
        if (active_cmdbuf) {
            if (backgrounded.load(std::memory_order_acquire)) {
                active_cmdbuf = nil;
                has_pre_pass_commands = false;
                MakeDirty(StateFlags::AllDirty);
            } else {
                @autoreleasepool {
                    const u64 tick = master_semaphore->CurrentTick();
                    master_semaphore->EncodeSignal(active_cmdbuf, tick);
                    [active_cmdbuf commit];
                    active_cmdbuf = nil;
                    has_pre_pass_commands = false;
                    last_submitted_tick = tick;
                    master_semaphore->NextTick();
                    MakeDirty(StateFlags::AllDirty);
                }
            }
        }
        wait_tick = last_submitted_tick;
    }
    if (wait_tick > 0) {
        master_semaphore->Wait(wait_tick);
    }
}

void Scheduler::Finish() {
    u64 wait_tick = 0;
    id<MTLCommandBuffer> pending_present = nil;
    {
        std::scoped_lock lock{submit_mutex};
        EndActiveRenderPass();
        if (active_cmdbuf) {
            if (backgrounded.load(std::memory_order_acquire)) {
                active_cmdbuf = nil;
                has_pre_pass_commands = false;
                MakeDirty(StateFlags::AllDirty);
            } else {
                @autoreleasepool {
                    const u64 tick = master_semaphore->CurrentTick();
                    master_semaphore->EncodeSignal(active_cmdbuf, tick);
                    [active_cmdbuf commit];
                    active_cmdbuf = nil;
                    has_pre_pass_commands = false;
                    last_submitted_tick = tick;
                    master_semaphore->NextTick();
                    MakeDirty(StateFlags::AllDirty);
                }
            }
        }
        pending_present = last_present_cmdbuf;
        last_present_cmdbuf = nil;
        wait_tick = last_submitted_tick;
    }
    if (wait_tick > 0) {
        master_semaphore->Wait(wait_tick);
    }
    if (pending_present != nil) {
        [pending_present waitUntilCompleted];
    }
    master_semaphore->DrainHandlers();
}

void Scheduler::Wait(u64 tick) {
    if (tick == 0) {
        return;
    }
    if (tick >= master_semaphore->CurrentTick()) {
        Flush();
    }
    master_semaphore->Wait(tick);
}

void Scheduler::LimitFramesInFlight(u32 max_in_flight) {
    // Track per-frame submitted ticks rather than raw command-buffer ticks: multi-pass titles
    // like Mario Kart 7 emit 2-4 mid-frame Flushes, so subtracting from last_submitted_tick
    // would accidentally stall on the current frame instead of pacing by `max_in_flight` frames!
    const u32 clamped = std::clamp<u32>(max_in_flight, 1u, static_cast<u32>(frame_ticks.size() - 1u));
    frame_ticks[frame_tick_count % frame_ticks.size()] = last_submitted_tick;
    ++frame_tick_count;
    if (frame_tick_count > clamped) {
        const u64 target = frame_ticks[(frame_tick_count - 1u - clamped) % frame_ticks.size()];
        if (target > 0 && !master_semaphore->IsFree(target)) {
            master_semaphore->Wait(target);
        }
    }
}

} // namespace Metal
