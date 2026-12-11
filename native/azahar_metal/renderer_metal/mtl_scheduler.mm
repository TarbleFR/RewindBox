// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

Scheduler::Scheduler(const Instance& instance_)
    : instance{instance_}, master_semaphore{std::make_unique<MasterSemaphore>(instance_)} {}

Scheduler::~Scheduler() {
    Finish();
}

id<MTLCommandBuffer> Scheduler::CommandBuffer() {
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
        // Committed ahead of the uncommitted `active_cmdbuf`, so Metal executes this presentation
        // strictly after all already-submitted prior passes and strictly before the kept-open pass.
        [present_cmd commit];
    }
}

void Scheduler::Finish() {
    u64 wait_tick = 0;
    {
        std::scoped_lock lock{submit_mutex};
        EndActiveRenderPass();
        if (active_cmdbuf) {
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
        wait_tick = last_submitted_tick;
    }
    if (wait_tick > 0) {
        master_semaphore->Wait(wait_tick);
    }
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
    if (last_submitted_tick > max_in_flight) {
        const u64 target = last_submitted_tick - max_in_flight;
        if (!master_semaphore->IsFree(target)) {
            master_semaphore->Wait(target);
        }
    }
}

} // namespace Metal
