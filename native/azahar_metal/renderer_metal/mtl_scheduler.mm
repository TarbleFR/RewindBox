// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CABase.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <map>
#include <string>
#include <vector>
#include <string>

#include "common/alignment.h"
#include "common/logging/log.h"
#include "common/scope_exit.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

Scheduler::Scheduler(const Instance& instance_)
    : instance{instance_}, master_semaphore{std::make_unique<MasterSemaphore>(instance_)} {
#if RB_HAS_METAL4_SDK
    if (instance.IsMetal4Active()) {
        if (@available(iOS 26.0, *)) {
            @autoreleasepool {
                id<MTLDevice> dev = instance.GetDevice();
                if (dev) {
                    for (u32 i = 0; i < kCmdSlotCount4; ++i) {
                        slots4[i].allocator = [dev newCommandAllocator];
                        slots4[i].cmdbuf = [dev newCommandBuffer];
                    }
                    for (u32 i = 0; i < kPresentSlotCount4; ++i) {
                        present_slots4[i].allocator = [dev newCommandAllocator];
                        present_slots4[i].cmdbuf = [dev newCommandBuffer];
                    }
                    for (u32 i = 0; i < kPrePassSlotCount4; ++i) {
                        prepass_slots4[i].allocator = [dev newCommandAllocator];
                        prepass_slots4[i].cmdbuf = [dev newCommandBuffer];
                    }
                    present_event4 = [dev newSharedEvent];
                    present_event4.label = @"AzaharMetal.PresentTimeline4";
                    present_event4.signaledValue = 0;
                    prepass_event4 = [dev newSharedEvent];
                    prepass_event4.label = @"AzaharMetal.PrePassTimeline4";
                    prepass_event4.signaledValue = 0;

                    auto make_table = [&](NSUInteger bufs, NSUInteger texs, NSUInteger smps) -> id {
                        MTL4ArgumentTableDescriptor* desc =
                            [[MTL4ArgumentTableDescriptor alloc] init];
                        desc.maxBufferBindCount = bufs;
                        desc.maxTextureBindCount = texs;
                        desc.maxSamplerStateBindCount = smps;
                        NSError* err = nil;
                        return [dev newArgumentTableWithDescriptor:desc error:&err];
                    };
                    vs_arg_table = make_table(20, 0, 0);
                    fs_arg_table = make_table(8, 8, 4);
                    cs_arg_table = make_table(4, 4, 2);
                    present_vs_arg_table = make_table(4, 0, 0);
                    present_fs_arg_table = make_table(4, 4, 2);
                    present_cs_arg_table = make_table(4, 4, 2);

                    inline_ring_buf4 =
                        [dev newBufferWithLength:kInlineRingSize4
                                         options:MTLResourceStorageModeShared |
                                                 MTLResourceCPUCacheModeWriteCombined];
                    if (inline_ring_buf4) {
                        inline_ring_buf4.label = @"AzaharMetal.InlineUniformRing4";
                        inline_mapped4 = static_cast<u8*>(inline_ring_buf4.contents);
                        instance.RegisterAllocation(inline_ring_buf4);
                    }
                }
            }
        }
    }
#endif
}

Scheduler::~Scheduler() {
    EndGpuProbeFrame();
    Finish();
    @autoreleasepool {
        if (inline_ring_buf4) {
            instance.UnregisterAllocation(inline_ring_buf4);
            instance.CommitResidencyIfNeeded();
            inline_ring_buf4 = nil;
            inline_mapped4 = nullptr;
        }
        present_cs_arg_table = nil;
        present_fs_arg_table = nil;
        present_vs_arg_table = nil;
        cs_arg_table = nil;
        fs_arg_table = nil;
        vs_arg_table = nil;
        present_event4 = nil;
        prepass_event4 = nil;
        for (auto& s : slots4) {
            s.cmdbuf = nil;
            s.allocator = nil;
        }
        for (auto& s : present_slots4) {
            s.cmdbuf = nil;
            s.allocator = nil;
        }
        for (auto& s : prepass_slots4) {
            s.cmdbuf = nil;
            s.allocator = nil;
        }
    }
}

int Scheduler::AcquireSlot4() {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        const int idx = static_cast<int>(slot4_cursor++ % kCmdSlotCount4);
        auto& slot = slots4[idx];
        if (slot.tick > 0 && !master_semaphore->IsFree(slot.tick)) {
            master_semaphore->Wait(slot.tick, WaitReason::CmdSlot4);
        }
        if (slot.allocator && slot.cmdbuf) {
            ResetTouchedTextures4();
            [(id<MTL4CommandAllocator>)slot.allocator reset];
            [(id<MTL4CommandBuffer>)slot.cmdbuf
                beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)slot.allocator];
            return idx;
        }
    }
#endif
    return -1;
}

int Scheduler::AcquirePresentSlot4() {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        const int idx = static_cast<int>(present_slot4_cursor++ % kPresentSlotCount4);
        auto& slot = present_slots4[idx];
        if (slot.tick > 0 && present_event4 && present_event4.signaledValue < slot.tick) {
            const auto t0 = std::chrono::steady_clock::now();
            [present_event4 waitUntilSignaledValue:slot.tick timeoutMS:5000];
            const auto dt_ns = static_cast<u64>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now() - t0)
                    .count());
            instance.Metrics().RecordSyncWait(WaitReason::PresentSlot4, dt_ns);
            last_present_slot_wait_ms += static_cast<double>(dt_ns) / 1.0e6;
        }
        if (slot.allocator && slot.cmdbuf) {
            [(id<MTL4CommandAllocator>)slot.allocator reset];
            [(id<MTL4CommandBuffer>)slot.cmdbuf
                beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)slot.allocator];
            return idx;
        }
    }
#endif
    return -1;
}

int Scheduler::AcquirePrePassSlot4() {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        const u64 done = prepass_event4 ? prepass_event4.signaledValue : ~u64{0};
        for (u32 attempt = 0; attempt < kPrePassSlotCount4; ++attempt) {
            const u32 idx = (prepass_slot4_cursor + attempt) % kPrePassSlotCount4;
            auto& slot = prepass_slots4[idx];
            if (slot.tick > 0 && done < slot.tick) {
                continue;
            }
            if (slot.allocator && slot.cmdbuf) {
                prepass_slot4_cursor = (idx + 1u) % kPrePassSlotCount4;
                [(id<MTL4CommandAllocator>)slot.allocator reset];
                [(id<MTL4CommandBuffer>)slot.cmdbuf
                    beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)slot.allocator];
                return static_cast<int>(idx);
            }
        }
    }
#endif
    return -1;
}

void Scheduler::NoteTextureTouchedInCb4(id<MTLTexture> tex) noexcept {
    if (!tex || cb_touched_tex_overflow || !instance.IsMetal4Active()) {
        return;
    }
    auto record_ptr = [&](const void* ptr) noexcept {
        if (!ptr || cb_touched_tex_overflow) {
            return;
        }
        for (u32 i = 0; i < cb_touched_tex_count; ++i) {
            if (cb_touched_tex_ptrs[i] == ptr) {
                return;
            }
        }
        if (cb_touched_tex_count >= kTouchedTexCap4) {
            cb_touched_tex_overflow = true;
            return;
        }
        cb_touched_tex_ptrs[cb_touched_tex_count++] = ptr;
    };
    record_ptr((__bridge const void*)tex);
    if (id<MTLTexture> parent = tex.parentTexture) {
        record_ptr((__bridge const void*)parent);
    }
}

bool Scheduler::IsTextureTouchedInCb4(id<MTLTexture> tex) const noexcept {
    if (!tex || cb_touched_tex_overflow) {
        return true;
    }
    const void* p0 = (__bridge const void*)tex;
    id<MTLTexture> parent = tex.parentTexture;
    const void* p1 = parent ? (__bridge const void*)parent : nullptr;
    for (u32 i = 0; i < cb_touched_tex_count; ++i) {
        if (cb_touched_tex_ptrs[i] == p0 || (p1 && cb_touched_tex_ptrs[i] == p1)) {
            return true;
        }
    }
    return false;
}

bool Scheduler::SubmitPrePassUpload4(const std::function<void(id)>& encode_cb) {
    if (!encode_cb || backgrounded.load(std::memory_order_acquire) || !instance.IsMetal4Active()) {
        return false;
    }
    std::scoped_lock lock{submit_mutex};
    if (backgrounded.load(std::memory_order_acquire)) {
        return false;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        @autoreleasepool {
            const int idx = AcquirePrePassSlot4();
            if (idx < 0) {
                return false;
            }
            id<MTL4CommandBuffer> p_cb = (id<MTL4CommandBuffer>)prepass_slots4[idx].cmdbuf;
            id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)instance.GetCommandQueue4();
            if (!p_cb || !q4) {
                return false;
            }
            p_cb.label = @"AzaharMetal.PrePassUpload4";
            id<MTL4ComputeCommandEncoder> enc = [p_cb computeCommandEncoder];
            if (!enc) {
                [p_cb endCommandBuffer];
                return false;
            }
            enc.label = @"AzaharMetal.PrePassUpload4";
            // Wait for any prior committed frame on q4 that may have sampled `dst` before
            // overwriting it ahead of the still-open uncommitted render pass.
            [enc barrierAfterQueueStages:(MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                            beforeStages:(MTLStageDispatch | MTLStageBlit)
                       visibilityOptions:MTL4VisibilityOptionDevice];
            encode_cb(enc);
            [enc endEncoding];
            [p_cb endCommandBuffer];
            instance.CommitResidencyIfNeeded();
            MTL4CommitOptions* opts = static_cast<MTL4CommitOptions*>(
                master_semaphore->MakeCommitOptions4(0, true, /*is_3ds_commit=*/true));
            id<MTL4CommandBuffer> cbs[1] = {p_cb};
            [q4 commit:cbs count:1 options:opts];
            if (prepass_event4) {
                const u64 ptick = ++prepass_seq4;
                [q4 signalEvent:prepass_event4 value:ptick];
                prepass_slots4[idx].tick = ptick;
            }
            return true;
        }
    }
#endif
    return false;
}

bool Scheduler::IsPresentFree(u64 ptick) const noexcept {
    if (ptick == 0 || !present_event4) {
        return true;
    }
    return present_event4.signaledValue >= ptick;
}

void Scheduler::DiscardActiveSlot4() {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (active_slot4_idx >= 0) {
            id cb = slots4[active_slot4_idx].cmdbuf;
            if (cb) {
                [(id<MTL4CommandBuffer>)cb endCommandBuffer];
            }
            active_slot4_idx = -1;
        }
    }
#endif
    if (pending_probe_cb4) {
        auto cb = std::move(pending_probe_cb4);
        pending_probe_cb4 = {};
        cb(0.0, 0.0);
    }
    has_pre_pass_commands = false;
    pending_write_stages4 = 0;
    ResetTouchedTextures4();
    MakeDirty(StateFlags::AllDirty);
}

double Scheduler::ComputePacedPresentTime(double pace_period_s) noexcept {
    if (pace_period_s <= 0.0) {
        next_present_time = 0.0;
        return 0.0;
    }
    const double now = CACurrentMediaTime();
    constexpr double kTargetLead = 0.004;
    constexpr double kMinLead = 0.001;
    constexpr double kMaxLead = 0.008;
    if (next_present_time <= 0.0) {
        next_present_time = now + kTargetLead;
        return 0.0;
    }
    next_present_time += pace_period_s;
    if (next_present_time < now + kMinLead) {
        next_present_time = now + kTargetLead;
        return 0.0;
    }
    if (next_present_time > now + kMaxLead) {
        next_present_time = now + kMaxLead;
    }
    return next_present_time;
}

void Scheduler::CommitSlot4(int slot_idx, u64 tick, id<CAMetalDrawable> drawable,
                            double pace_period_s) {
    std::function<void(double, double)> probe_cb;
    if (tick > 0 && pending_probe_cb4) {
        probe_cb = std::move(pending_probe_cb4);
        pending_probe_cb4 = {};
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (slot_idx < 0) {
            if (probe_cb) probe_cb(0.0, 0.0);
            return;
        }
        id cb = (tick > 0) ? slots4[slot_idx].cmdbuf : present_slots4[slot_idx].cmdbuf;
        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)instance.GetCommandQueue4();
        if (!cb || !q4) {
            if (probe_cb) probe_cb(0.0, 0.0);
            return;
        }
        if (tick > 0) {
            const auto t0 = std::chrono::steady_clock::now();
            [(id<MTL4CommandBuffer>)cb endCommandBuffer];
            const auto t1 = std::chrono::steady_clock::now();
            instance.CommitResidencyIfNeeded();
            const auto t2 = std::chrono::steady_clock::now();
            MTL4CommitOptions* opts = static_cast<MTL4CommitOptions*>(
                master_semaphore->MakeCommitOptions4(tick, drawable == nil, false,
                                                     std::move(probe_cb)));
            if (drawable) {
                [q4 waitForDrawable:drawable];
            }
            id<MTL4CommandBuffer> cbs[1] = {(id<MTL4CommandBuffer>)cb};
            [q4 commit:cbs count:1 options:opts];
            if (drawable) {
                [q4 signalDrawable:drawable];
                const double target_time = ComputePacedPresentTime(pace_period_s);
                if (target_time > 0.0) {
                    [drawable presentAtTime:target_time];
                } else {
                    [drawable present];
                }
            }
            master_semaphore->SignalOnQueue4(q4, tick);
            slots4[slot_idx].tick = tick;
            ResetTouchedTextures4();
            const auto t3 = std::chrono::steady_clock::now();
            auto& metrics = instance.Metrics();
            metrics.flush_cb_end_ns.fetch_add(
                static_cast<u64>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(t1 - t0).count()),
                std::memory_order_relaxed);
            metrics.flush_residency_ns.fetch_add(
                static_cast<u64>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(t2 - t1).count()),
                std::memory_order_relaxed);
            metrics.flush_q_commit_ns.fetch_add(
                static_cast<u64>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(t3 - t2).count()),
                std::memory_order_relaxed);
        } else {
            [(id<MTL4CommandBuffer>)cb endCommandBuffer];
            instance.CommitResidencyIfNeeded();
            // Exclude drawable-waited commits from RecordGpuInterval so [q4 waitForDrawable:]
            // VSync pacing never poisons reported GPU busy time.
            MTL4CommitOptions* opts = static_cast<MTL4CommitOptions*>(
                master_semaphore->MakeCommitOptions4(tick, drawable == nil));
            if (drawable) {
                [q4 waitForDrawable:drawable];
            }
            id<MTL4CommandBuffer> cbs[1] = {(id<MTL4CommandBuffer>)cb};
            [q4 commit:cbs count:1 options:opts];
            if (drawable) {
                [q4 signalDrawable:drawable];
                const double target_time = ComputePacedPresentTime(pace_period_s);
                if (target_time > 0.0) {
                    [drawable presentAtTime:target_time];
                } else {
                    [drawable present];
                }
            }
            if (present_event4) {
                const u64 ptick = ++present_seq4;
                [q4 signalEvent:present_event4 value:ptick];
                present_slots4[slot_idx].tick = ptick;
            }
        }
        return;
    }
#else
    (void)slot_idx;
    (void)tick;
    (void)drawable;
    (void)pace_period_s;
#endif
    if (probe_cb) {
        probe_cb(0.0, 0.0);
    }
}

id Scheduler::CommandBuffer4() {
    if (!instance.IsMetal4Active() || backgrounded.load(std::memory_order_acquire)) {
        return nil;
    }
    if (active_slot4_idx < 0) {
        active_slot4_idx = AcquireSlot4();
        if (active_slot4_idx >= 0) {
            id cb = slots4[active_slot4_idx].cmdbuf;
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                ((id<MTL4CommandBuffer>)cb).label = @"AzaharMetal.FrameCmdBuf4";
            }
#endif
        }
    }
    return (active_slot4_idx >= 0) ? slots4[active_slot4_idx].cmdbuf : nil;
}

std::pair<u64, void*> Scheduler::AllocateInline4(u32 size, u32 align) {
    constexpr u32 quarter_size = kInlineRingSize4 / 4u;
    if (!inline_ring_buf4 || !inline_mapped4 || size == 0 || size > quarter_size) {
        return {0, nullptr};
    }
    const u32 alignment = std::max<u32>(16u, align);
    u32 off = static_cast<u32>(Common::AlignUp<u64>(inline_cursor4, alignment));
    const u32 prev_q = (inline_cursor4 > 0) ? ((inline_cursor4 - 1u) / quarter_size) : 0u;
    bool wrapped = false;
    if (off + size > kInlineRingSize4) {
        off = 0;
        wrapped = true;
    }
    const u32 q_start = off / quarter_size;
    const u32 q_end = (off + size - 1u) / quarter_size;
    const u32 q_check_begin = (wrapped || inline_cursor4 == 0) ? q_start : std::max(q_start, prev_q + 1u);
    const u64 cur_tick = CurrentTick();
    for (u32 q = q_check_begin; q <= q_end; ++q) {
        const u64 protect_tick = inline_quarter_ticks4[q];
        if (protect_tick > 0 && protect_tick < cur_tick && !master_semaphore->IsFree(protect_tick)) {
            master_semaphore->Wait(protect_tick, WaitReason::CmdSlot4);
        } else if (protect_tick >= cur_tick && wrapped) {
            LOG_WARNING(Render, "Metal 4: inline ring wrapped within uncommitted tick {}", cur_tick);
        }
    }
    inline_cursor4 = off + size;
    for (u32 q = q_start; q <= q_end; ++q) {
        inline_quarter_ticks4[q] = cur_tick;
    }
    return {static_cast<u64>(inline_ring_buf4.gpuAddress) + off, inline_mapped4 + off};
}

id Scheduler::BeginComputeOrBlit4(NSString* label) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        id cb = CommandBuffer4();
        if (!cb) return nil;
        id<MTL4ComputeCommandEncoder> enc = [(id<MTL4CommandBuffer>)cb computeCommandEncoder];
        if (!enc) return nil;
        if (label) {
            enc.label = label;
        }
        if (gpu_probe_active) {
            const char* tag = "cmp";
            if (label) {
                if ([label containsString:@"FeedbackCopy"]) {
                    tag = "fbc";
                } else if ([label containsString:@"CopyTextures"]) {
                    tag = "copy";
                } else if ([label containsString:@"DetachPartial"]) {
                    tag = "detach";
                } else if ([label containsString:@"DeferredDepth"]) {
                    tag = "def_d";
                } else if ([label containsString:@"UploadCustom"]) {
                    tag = "up_cust";
                } else if ([label containsString:@"Upload"]) {
                    tag = "upload";
                } else if ([label containsString:@"Download"]) {
                    tag = "dl";
                } else if ([label containsString:@"PreStage"]) {
                    tag = "pre_d";
                }
            }
            std::snprintf(probe_compute_tag4, sizeof(probe_compute_tag4), "%s", tag);
            probe_compute_w4 = 0;
            probe_compute_h4 = 0;
            probe_compute_cw4 = 0;
            probe_compute_ch4 = 0;
        }
        if (pending_write_stages4 != 0) {
            MTLStages after_stages = 0;
            if (pending_write_stages4 & kWriteStageFragment4) {
                after_stages |= MTLStageFragment;
            }
            if (pending_write_stages4 & kWriteStageComputeBlit4) {
                after_stages |= (MTLStageDispatch | MTLStageBlit);
            }
            if (after_stages != 0) {
                [enc barrierAfterQueueStages:after_stages
                                beforeStages:(MTLStageDispatch | MTLStageBlit)
                           visibilityOptions:MTL4VisibilityOptionDevice];
            }
            pending_write_stages4 = 0;
        }
        return enc;
    }
#else
    (void)label;
#endif
    return nil;
}

void Scheduler::EndComputeOrBlit4(id encoder) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (encoder) {
            [(id<MTL4ComputeCommandEncoder>)encoder endEncoding];
            MarkComputeOrBlitWrite4();
            NoteNonPassCommand();
            if (gpu_probe_active) {
                GpuProbeOp op{};
                std::snprintf(op.tag, sizeof(op.tag), "%s",
                              probe_compute_tag4[0] ? probe_compute_tag4 : "cmp");
                op.w = probe_compute_w4;
                op.h = probe_compute_h4;
                op.copy_w = probe_compute_cw4;
                op.copy_h = probe_compute_ch4;
                probe_compute_tag4[0] = '\0';
                probe_compute_w4 = 0;
                probe_compute_h4 = 0;
                probe_compute_cw4 = 0;
                probe_compute_ch4 = 0;
                RecordAndFlushProbeOp4(op);
            }
        }
    }
#else
    (void)encoder;
#endif
}

void Scheduler::EmitRenderPassEntryBarrier4(id render_encoder) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (render_encoder && pending_write_stages4 != 0) {
            MTLStages after_stages = 0;
            if (pending_write_stages4 & kWriteStageFragment4) {
                after_stages |= MTLStageFragment;
            }
            if (pending_write_stages4 & kWriteStageComputeBlit4) {
                after_stages |= (MTLStageDispatch | MTLStageBlit);
            }
            if (after_stages != 0) {
                // PICA vertex shaders only read CPU-written shared vertex/uniform buffers,
                // allowing A18 Pro Vertex + Tiler stages of the next pass to overlap with prior
                // Fragment/Blit stages while ensuring L1/L2 visibility before Fragment runs.
                [(id<MTL4CommandEncoder>)render_encoder
                    barrierAfterQueueStages:after_stages
                               beforeStages:MTLStageFragment
                          visibilityOptions:MTL4VisibilityOptionDevice];
            }
            pending_write_stages4 = 0;
        }
    }
#else
    (void)render_encoder;
#endif
}

id<MTLCommandBuffer> Scheduler::CommandBuffer() {
    if (instance.IsMetal4Active() || backgrounded.load(std::memory_order_acquire)) {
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
    is_submitting = true;
    SCOPE_EXIT({ is_submitting = false; });
    EndActiveRenderPass();
    if (instance.IsMetal4Active()) {
        if (active_slot4_idx < 0) {
            if (pending_probe_cb4) {
                auto cb = std::move(pending_probe_cb4);
                pending_probe_cb4 = {};
                cb(0.0, 0.0);
            }
            return;
        }
        if (backgrounded.load(std::memory_order_acquire)) {
            DiscardActiveSlot4();
            return;
        }
        @autoreleasepool {
            const u64 tick = master_semaphore->CurrentTick();
            CommitSlot4(active_slot4_idx, tick, nil);
            active_slot4_idx = -1;
            has_pre_pass_commands = false;
            last_submitted_tick = tick;
            master_semaphore->NextTick();
            MakeDirty(StateFlags::AllDirty);
        }
        return;
    }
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

void Scheduler::FlushAndPresent(id<CAMetalDrawable> drawable, double pace_period_s) {
    std::scoped_lock lock{submit_mutex};
    is_submitting = true;
    SCOPE_EXIT({ is_submitting = false; });
    EndActiveRenderPass();
    if (instance.IsMetal4Active()) {
        if (backgrounded.load(std::memory_order_acquire)) {
            DiscardActiveSlot4();
            return;
        }
        @autoreleasepool {
            if (!CommandBuffer4()) {
                return;
            }
            const u64 tick = master_semaphore->CurrentTick();
            CommitSlot4(active_slot4_idx, tick, drawable, pace_period_s);
            active_slot4_idx = -1;
            has_pre_pass_commands = false;
            last_submitted_tick = tick;
            master_semaphore->NextTick();
            MakeDirty(StateFlags::AllDirty);
        }
        return;
    }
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
            const double target_time = ComputePacedPresentTime(pace_period_s);
            if (target_time > 0.0) {
                [cmd presentDrawable:drawable atTime:target_time];
            } else {
                [cmd presentDrawable:drawable];
            }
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

void Scheduler::PresentWithoutEndingPass(id<CAMetalDrawable> drawable,
                                         const std::function<void(id)>& encode_present,
                                         double pace_period_s) {
    std::scoped_lock lock{submit_mutex};
    if (backgrounded.load(std::memory_order_acquire)) {
        return;
    }
    if (instance.IsMetal4Active()) {
        @autoreleasepool {
            const int p_idx = AcquirePresentSlot4();
            if (p_idx < 0) return;
            id p_cb = present_slots4[p_idx].cmdbuf;
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                ((id<MTL4CommandBuffer>)p_cb).label = @"AzaharMetal.PresentCmdBuf4";
            }
#endif
            if (encode_present) {
                encode_present(p_cb);
            }
            CommitSlot4(p_idx, 0, drawable, pace_period_s);
        }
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
            const double target_time = ComputePacedPresentTime(pace_period_s);
            if (target_time > 0.0) {
                [present_cmd presentDrawable:drawable atTime:target_time];
            } else {
                [present_cmd presentDrawable:drawable];
            }
        }
        // Track GPU time & error status on the kept-open-pass presentation buffer without
        // signaling MasterSemaphore (which belongs to the still-uncommitted active_cmdbuf).
        // Retain the latest present command buffer so Scheduler::Finish() drains it before
        // teardown or background suspension (eliminating completedHandler use-after-free).
        const Instance* inst = &instance;
        std::atomic<u32>* err_counter = &present_error_log_count;
        auto drain = master_semaphore->AcquireHandlerToken();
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
                inst->Metrics().RecordGpuInterval(start, end);
            }
            drain->Release();
        }];
        last_present_cmdbuf = present_cmd;
        // Committed ahead of the uncommitted `active_cmdbuf`, so Metal executes this presentation
        // strictly after all already-submitted prior passes and strictly before the kept-open pass.
        [present_cmd commit];
    }
}

void Scheduler::PresentSubBuffer(id<CAMetalDrawable> drawable,
                                 const std::function<void(id)>& encode_cb,
                                 double min_duration_s,
                                 NSString* label) {
    std::scoped_lock lock{submit_mutex};
    if (backgrounded.load(std::memory_order_acquire)) {
        return;
    }
    if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            @autoreleasepool {
                const int p_idx = AcquirePresentSlot4();
                if (p_idx < 0) return;
                id<MTL4CommandBuffer> p_cb = (id<MTL4CommandBuffer>)present_slots4[p_idx].cmdbuf;
                id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)instance.GetCommandQueue4();
                if (!p_cb || !q4) return;
                p_cb.label = label ?: @"AzaharMetal.PresentSub4";
                if (encode_cb) {
                    encode_cb(p_cb);
                }
                [p_cb endCommandBuffer];
                instance.CommitResidencyIfNeeded();
                // Offscreen CB1 (drawable == nil) performs Spatial + Compose + OpticalFlow + FI
                // without waitForDrawable and IS measured; CB2/CB3 wait for drawables and are
                // excluded from gpu_ms while keeping GPU error reporting active.
                MTL4CommitOptions* opts = static_cast<MTL4CommitOptions*>(
                    master_semaphore->MakeCommitOptions4(0, drawable == nil));
                if (drawable) {
                    [q4 waitForDrawable:drawable];
                }
                id<MTL4CommandBuffer> cbs[1] = {p_cb};
                [q4 commit:cbs count:1 options:opts];
                if (drawable) {
                    [q4 signalDrawable:drawable];
#if !TARGET_OS_SIMULATOR
                    if (min_duration_s > 0.0) {
                        [drawable presentAfterMinimumDuration:min_duration_s];
                    } else
#endif
                    {
                        [drawable present];
                    }
                }
                if (present_event4) {
                    const u64 ptick = ++present_seq4;
                    [q4 signalEvent:present_event4 value:ptick];
                    present_slots4[p_idx].tick = ptick;
                }
            }
        }
#endif
        return;
    }
    @autoreleasepool {
        id<MTLCommandQueue> queue = instance.GetCommandQueue();
        if (!queue) {
            return;
        }
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        if (!cmd) {
            return;
        }
        cmd.label = label ?: @"AzaharMetal.PresentSub";
        if (encode_cb) {
            encode_cb(cmd);
        }
        if (drawable) {
#if !TARGET_OS_SIMULATOR
            if (min_duration_s > 0.0) {
                [cmd presentDrawable:drawable afterMinimumDuration:min_duration_s];
            } else
#endif
            {
                [cmd presentDrawable:drawable];
            }
        }
        const Instance* inst = &instance;
        std::atomic<u32>* err_counter = &present_error_log_count;
        auto drain = master_semaphore->AcquireHandlerToken();
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            if (completed.status == MTLCommandBufferStatusError) {
                NSError* err = completed.error;
                const char* desc = err ? err.localizedDescription.UTF8String : "unknown";
                const long code = err ? static_cast<long>(err.code) : -1L;
                LOG_ERROR(Render, "Metal present sub command buffer error (code={}): {}", code, desc);
                if (err_counter->fetch_add(1, std::memory_order_relaxed) < 16) {
                    inst->EmitDiagnostic("rb-metal",
                                         "gpu_present_error code=" + std::to_string(code) +
                                             " desc=" + desc);
                }
            }
            const CFTimeInterval start = completed.GPUStartTime;
            const CFTimeInterval end = completed.GPUEndTime;
            if (end > start && start > 0.0) {
                inst->Metrics().RecordGpuInterval(start, end);
            }
            drain->Release();
        }];
        last_present_cmdbuf = cmd;
        [cmd commit];
    }
}

u64 Scheduler::SubmitFiOffscreen4(const std::function<void(id)>& encode_cb,
                                  id<MTLSharedEvent> wait_consumed_event,
                                  u64 wait_consumed_val,
                                  id<MTLSharedEvent> signal_ready_event,
                                  u64 signal_ready_val,
                                  NSString* label) {
    std::scoped_lock lock{submit_mutex};
    if (backgrounded.load(std::memory_order_acquire) || !instance.IsMetal4Active()) {
        return 0u;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        @autoreleasepool {
            const int p_idx = AcquirePresentSlot4();
            if (p_idx < 0) {
                return 0u;
            }
            id<MTL4CommandBuffer> p_cb = (id<MTL4CommandBuffer>)present_slots4[p_idx].cmdbuf;
            id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)instance.GetCommandQueue4();
            if (!p_cb || !q4) {
                return 0u;
            }
            p_cb.label = label ?: @"AzaharMetal.FG.Offscreen4";
            if (encode_cb) {
                encode_cb(p_cb);
            }
            [p_cb endCommandBuffer];
            instance.CommitResidencyIfNeeded();
            MTL4CommitOptions* opts = static_cast<MTL4CommitOptions*>(
                master_semaphore->MakeCommitOptions4(0, true));
            if (wait_consumed_event && wait_consumed_val > 0 &&
                wait_consumed_event.signaledValue < wait_consumed_val) {
                [q4 waitForEvent:wait_consumed_event value:wait_consumed_val];
            }
            id<MTL4CommandBuffer> cbs[1] = {p_cb};
            [q4 commit:cbs count:1 options:opts];
            if (signal_ready_event && signal_ready_val > 0) {
                [q4 signalEvent:signal_ready_event value:signal_ready_val];
            }
            u64 ptick = 0u;
            if (present_event4) {
                ptick = ++present_seq4;
                [q4 signalEvent:present_event4 value:ptick];
                present_slots4[p_idx].tick = ptick;
                last_fi_offscreen_ptick4 = ptick;
            }
            return ptick;
        }
    }
#else
    (void)encode_cb;
    (void)wait_consumed_event;
    (void)wait_consumed_val;
    (void)signal_ready_event;
    (void)signal_ready_val;
    (void)label;
#endif
    return 0u;
}

void Scheduler::FlushAndWait(WaitReason reason) {
    u64 wait_tick = 0;
    {
        std::scoped_lock lock{submit_mutex};
        is_submitting = true;
        SCOPE_EXIT({ is_submitting = false; });
        EndActiveRenderPass();
        if (instance.IsMetal4Active()) {
            if (active_slot4_idx >= 0) {
                if (backgrounded.load(std::memory_order_acquire)) {
                    DiscardActiveSlot4();
                } else {
                    @autoreleasepool {
                        const u64 tick = master_semaphore->CurrentTick();
                        CommitSlot4(active_slot4_idx, tick, nil);
                        active_slot4_idx = -1;
                        has_pre_pass_commands = false;
                        last_submitted_tick = tick;
                        master_semaphore->NextTick();
                        MakeDirty(StateFlags::AllDirty);
                    }
                }
            }
            wait_tick = last_submitted_tick;
        } else {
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
    }
    if (wait_tick > 0) {
        master_semaphore->Wait(wait_tick, reason);
    }
}

void Scheduler::Finish() {
    u64 wait_tick = 0;
    u64 wait_present4 = 0;
    u64 wait_prepass4 = 0;
    id<MTLCommandBuffer> pending_present = nil;
    {
        std::scoped_lock lock{submit_mutex};
        is_submitting = true;
        SCOPE_EXIT({ is_submitting = false; });
        next_present_time = 0.0;
        EndActiveRenderPass();
        if (instance.IsMetal4Active()) {
            if (active_slot4_idx >= 0) {
                if (backgrounded.load(std::memory_order_acquire)) {
                    DiscardActiveSlot4();
                } else {
                    @autoreleasepool {
                        const u64 tick = master_semaphore->CurrentTick();
                        CommitSlot4(active_slot4_idx, tick, nil);
                        active_slot4_idx = -1;
                        has_pre_pass_commands = false;
                        last_submitted_tick = tick;
                        master_semaphore->NextTick();
                        MakeDirty(StateFlags::AllDirty);
                    }
                }
            }
            wait_present4 = present_seq4;
            wait_prepass4 = prepass_seq4;
            wait_tick = last_submitted_tick;
        } else {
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
    }
    if (wait_tick > 0) {
        master_semaphore->Wait(wait_tick);
    }
    if (wait_present4 > 0 && present_event4 && present_event4.signaledValue < wait_present4) {
        if (@available(iOS 15.0, *)) {
            [present_event4 waitUntilSignaledValue:wait_present4 timeoutMS:5000];
        }
    }
    if (wait_prepass4 > 0 && prepass_event4 && prepass_event4.signaledValue < wait_prepass4) {
        if (@available(iOS 15.0, *)) {
            [prepass_event4 waitUntilSignaledValue:wait_prepass4 timeoutMS:5000];
        }
    }
    if (pending_present != nil) {
        [pending_present waitUntilCompleted];
    }
    master_semaphore->DrainHandlers();
}

void Scheduler::Wait(u64 tick, WaitReason reason) {
    if (tick == 0) {
        return;
    }
    if (tick >= master_semaphore->CurrentTick()) {
        Flush();
    }
    master_semaphore->Wait(tick, reason);
}

void Scheduler::WaitPresent4(u64 ptick, WaitReason reason) {
    if (ptick == 0 || ptick > present_seq4 || !present_event4) {
        return;
    }
    if (present_event4.signaledValue >= ptick) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 15.0, *)) {
        const auto t0 = std::chrono::steady_clock::now();
        [present_event4 waitUntilSignaledValue:ptick timeoutMS:5000];
        const auto dt_ns = static_cast<u64>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() - t0)
                .count());
        instance.Metrics().RecordSyncWait(reason, dt_ns);
    }
#endif
}

void Scheduler::EmitGpuProbeSummary(const Instance& inst, const GpuProbeSession& session) {
    static constexpr const char* kWhyNames[] = {"idle", "tgt", "clr", "st", "cmd"};
    double sum_ms = 0.0;
    double pass_ms = 0.0, shw_ms = 0.0, fbc_ms = 0.0, clr_ms = 0.0, blt_ms = 0.0, cpy_ms = 0.0,
           oth_ms = 0.0;
    u32 pass_n = 0, shw_n = 0, fbc_n = 0, clr_n = 0, blt_n = 0, cpy_n = 0, oth_n = 0;
    u64 total_draws = 0, total_verts = 0;

    std::vector<std::pair<double, double>> intervals;
    intervals.reserve(session.op_count);
    double frame_t0 = 0.0;

    struct Bucket {
        u32 count{0};
        double sum_ms{0.0};
        u64 draws{0};
        u64 verts{0};
    };
    std::map<std::string, Bucket> buckets;

    std::vector<u32> order;
    order.reserve(session.op_count);
    for (u32 i = 0; i < session.op_count; ++i) {
        const auto& op = session.ops[i];
        order.push_back(i);
        sum_ms += op.gpu_ms;
        total_draws += op.draws;
        total_verts += op.verts;
        if (op.gpu_end_s > op.gpu_start_s && op.gpu_start_s > 0.0) {
            intervals.emplace_back(op.gpu_start_s, op.gpu_end_s);
            if (frame_t0 == 0.0 || op.gpu_start_s < frame_t0) {
                frame_t0 = op.gpu_start_s;
            }
        }
        if (std::strcmp(op.tag, "pass") == 0) {
            pass_ms += op.gpu_ms;
            ++pass_n;
        } else if (std::strcmp(op.tag, "shadow") == 0) {
            shw_ms += op.gpu_ms;
            ++shw_n;
        } else if (std::strcmp(op.tag, "fbc") == 0) {
            fbc_ms += op.gpu_ms;
            ++fbc_n;
        } else if (std::strncmp(op.tag, "clr_", 4) == 0 || std::strcmp(op.tag, "mat_st") == 0) {
            clr_ms += op.gpu_ms;
            ++clr_n;
        } else if (std::strncmp(op.tag, "blit_", 5) == 0) {
            blt_ms += op.gpu_ms;
            ++blt_n;
        } else if (std::strcmp(op.tag, "copy") == 0 || std::strcmp(op.tag, "detach") == 0 ||
                   std::strcmp(op.tag, "def_d") == 0) {
            cpy_ms += op.gpu_ms;
            ++cpy_n;
        } else {
            oth_ms += op.gpu_ms;
            ++oth_n;
        }
        char key[64];
        if (op.copy_w > 0 && (op.copy_w != op.w || op.copy_h != op.h)) {
            std::snprintf(key, sizeof(key), "%s %ux%u(r=%ux%u)", op.tag[0] ? op.tag : "?", op.w,
                          op.h, op.copy_w, op.copy_h);
        } else {
            std::snprintf(key, sizeof(key), "%s %ux%u", op.tag[0] ? op.tag : "?", op.w, op.h);
        }
        auto& b = buckets[key];
        ++b.count;
        b.sum_ms += op.gpu_ms;
        b.draws += op.draws;
        b.verts += op.verts;
    }

    double union_ms = 0.0;
    if (!intervals.empty()) {
        std::sort(intervals.begin(), intervals.end());
        double cur_s = intervals[0].first;
        double cur_e = intervals[0].second;
        for (std::size_t i = 1; i < intervals.size(); ++i) {
            if (intervals[i].first <= cur_e) {
                cur_e = std::max(cur_e, intervals[i].second);
            } else {
                union_ms += (cur_e - cur_s) * 1000.0;
                cur_s = intervals[i].first;
                cur_e = intervals[i].second;
            }
        }
        union_ms += (cur_e - cur_s) * 1000.0;
    }

    char line[512];
    std::snprintf(
        line, sizeof(line),
        "f=%llu util=%.0f%% sh2t=%u ops=%u union=%.2fms sum=%.2fms pass=%.2f(%u) shw=%.2f(%u) "
        "fbc=%.2f(%u) clr=%.2f(%u) blt=%.2f(%u) cpy=%.2f(%u) oth=%.2f(%u) draws=%llu verts=%llu "
        "trunc=%u",
        static_cast<unsigned long long>(session.frame_idx), session.trigger_util * 100.0,
        session.trigger_sh2, session.op_count, union_ms, sum_ms, pass_ms, pass_n, shw_ms, shw_n,
        fbc_ms, fbc_n, clr_ms, clr_n, blt_ms, blt_n, cpy_ms, cpy_n, oth_ms, oth_n,
        static_cast<unsigned long long>(total_draws),
        static_cast<unsigned long long>(total_verts), session.truncated ? 1u : 0u);
    inst.EmitDiagnostic("rb-metal-gpuprof", line);

    // Emit top-8 aggregated (tag, WxH) buckets sorted by total GPU time.
    std::vector<std::pair<std::string, Bucket>> sorted_buckets(buckets.begin(), buckets.end());
    std::sort(sorted_buckets.begin(), sorted_buckets.end(),
              [](const auto& a, const auto& b) { return a.second.sum_ms > b.second.sum_ms; });
    const std::size_t top_b = std::min<std::size_t>(sorted_buckets.size(), 8u);
    for (std::size_t i = 0; i < top_b; ++i) {
        const auto& [k, b] = sorted_buckets[i];
        std::snprintf(line, sizeof(line),
                      "f=%llu b#%zu %s n=%u sum=%.2fms avg=%.2fms drw=%llu vtx=%llu",
                      static_cast<unsigned long long>(session.frame_idx), i + 1u, k.c_str(),
                      b.count, b.sum_ms, b.count ? (b.sum_ms / static_cast<double>(b.count)) : 0.0,
                      static_cast<unsigned long long>(b.draws),
                      static_cast<unsigned long long>(b.verts));
        inst.EmitDiagnostic("rb-metal-gpuprof", line);
    }

    // Emit chronological op sequence with full pass/rect details (non-zero counters only).
    const u32 seq_n = std::min<u32>(session.op_count, 64u);
    for (u32 idx = 0; idx < seq_n; ++idx) {
        const auto& op = session.ops[idx];
        const bool is_rp =
            (std::strcmp(op.tag, "pass") == 0 || std::strcmp(op.tag, "shadow") == 0);
        const double t0_ms =
            (frame_t0 > 0.0 && op.gpu_start_s >= frame_t0) ? (op.gpu_start_s - frame_t0) * 1000.0
                                                           : 0.0;
        const double t1_ms =
            (frame_t0 > 0.0 && op.gpu_end_s >= frame_t0) ? (op.gpu_end_s - frame_t0) * 1000.0
                                                         : 0.0;
        std::string msg;
        msg.reserve(224);
        char head[160];
        if (op.copy_w > 0 && (op.copy_w != op.w || op.copy_h != op.h)) {
            std::snprintf(head, sizeof(head),
                          "f=%llu op#%02u %s %ux%u(r=%ux%u) dur=%.2fms [+%.2f..+%.2f]",
                          static_cast<unsigned long long>(session.frame_idx), idx,
                          op.tag[0] ? op.tag : "?", op.w, op.h, op.copy_w, op.copy_h, op.gpu_ms,
                          t0_ms, t1_ms);
        } else if (is_rp && op.fmt[0] != '\0') {
            std::snprintf(head, sizeof(head),
                          "f=%llu op#%02u %s %ux%u %s dur=%.2fms [+%.2f..+%.2f]",
                          static_cast<unsigned long long>(session.frame_idx), idx,
                          op.tag[0] ? op.tag : "?", op.w, op.h, op.fmt, op.gpu_ms, t0_ms, t1_ms);
        } else {
            std::snprintf(head, sizeof(head),
                          "f=%llu op#%02u %s %ux%u dur=%.2fms [+%.2f..+%.2f]",
                          static_cast<unsigned long long>(session.frame_idx), idx,
                          op.tag[0] ? op.tag : "?", op.w, op.h, op.gpu_ms, t0_ms, t1_ms);
        }
        msg += head;
        if (is_rp) {
            const char* why = (op.split_why < 5u) ? kWhyNames[op.split_why] : "?";
            char rp_part[128];
            std::snprintf(rp_part, sizeof(rp_part), " C:%s D:%s S:%s why=%s drw=%u vtx=%u",
                          op.c_ls, op.d_ls, op.s_ls, why, op.draws, op.verts);
            msg += rp_part;
            auto append_nz = [&](const char* name, u32 val) {
                if (val != 0) {
                    char tok[32];
                    std::snprintf(tok, sizeof(tok), " %s=%u", name, val);
                    msg += tok;
                }
            };
            append_nz("lit", op.lit);
            append_nz("maxL", op.max_lights);
            append_nz("sh2", op.sh2);
            append_nz("fog", op.fog);
            append_nz("dmap", op.dmap);
            append_nz("at", op.at);
            append_nz("bl", op.bl);
            append_nz("fbf", op.fbf);
            append_nz("pmask", op.pmask);
            append_nz("dw", op.dw);
            append_nz("zwr", op.zwr);
        }
        inst.EmitDiagnostic("rb-metal-gpuprof", msg);
    }
}

void Scheduler::BeginGpuProbeFrame(u64 frame_idx, double trigger_util, u32 trigger_sh2) {
    if (!instance.IsMetal4Active() || backgrounded.load(std::memory_order_acquire)) {
        return;
    }
    if (gpu_probe_active || gpu_probe_session) {
        EndGpuProbeFrame();
    }
    Flush();
    gpu_probe_session = std::make_shared<GpuProbeSession>();
    gpu_probe_session->frame_idx = frame_idx;
    gpu_probe_session->trigger_util = trigger_util;
    gpu_probe_session->trigger_sh2 = trigger_sh2;
    gpu_probe_session->pending.store(1u, std::memory_order_relaxed);
    gpu_probe_active = true;
}

void Scheduler::EndGpuProbeFrame() {
    if (!gpu_probe_active && !gpu_probe_session) {
        return;
    }
    if (gpu_probe_active && !is_submitting && active_slot4_idx >= 0) {
        Flush();
    }
    gpu_probe_active = false;
    if (pending_probe_cb4) {
        auto cb = std::move(pending_probe_cb4);
        pending_probe_cb4 = {};
        cb(0.0, 0.0);
    }
    auto session = std::move(gpu_probe_session);
    if (session && session->pending.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
        EmitGpuProbeSummary(instance, *session);
    }
}

void Scheduler::RecordAndFlushProbeOp4(const GpuProbeOp& op) {
    if (!gpu_probe_active || !gpu_probe_session || !instance.IsMetal4Active()) {
        return;
    }
    if (pending_probe_cb4) {
        auto prev = std::move(pending_probe_cb4);
        pending_probe_cb4 = {};
        prev(0.0, 0.0);
    }
    if (gpu_probe_session->op_count >= GpuProbeSession::kMaxOps) {
        gpu_probe_session->truncated = true;
        return;
    }
    const u32 idx = gpu_probe_session->op_count++;
    gpu_probe_session->ops[idx] = op;
    auto session = gpu_probe_session;
    session->pending.fetch_add(1u, std::memory_order_acq_rel);
    const Instance* inst = &instance;
    pending_probe_cb4 = [session, idx, inst](double start_s, double end_s) {
        session->ops[idx].gpu_start_s = start_s;
        session->ops[idx].gpu_end_s = end_s;
        session->ops[idx].gpu_ms =
            (end_s > start_s && start_s > 0.0) ? (end_s - start_s) * 1000.0 : 0.0;
        if (session->pending.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
            EmitGpuProbeSummary(*inst, *session);
        }
    };
    if (active_slot4_idx < 0) {
        auto cb = std::move(pending_probe_cb4);
        pending_probe_cb4 = {};
        cb(0.0, 0.0);
        return;
    }
    if (is_submitting) {
        if (backgrounded.load(std::memory_order_acquire)) {
            DiscardActiveSlot4();
        } else {
            @autoreleasepool {
                const u64 tick = master_semaphore->CurrentTick();
                CommitSlot4(active_slot4_idx, tick, nil);
                active_slot4_idx = -1;
                has_pre_pass_commands = false;
                last_submitted_tick = tick;
                master_semaphore->NextTick();
                MakeDirty(StateFlags::AllDirty);
            }
        }
    } else {
        Flush();
    }
}

void Scheduler::LimitFramesInFlight(u32 max_in_flight) {
    // Track per-frame submitted ticks rather than raw command-buffer ticks: multi-pass titles
    // like Mario Kart 7 emit 2-4 mid-frame Flushes, so subtracting from last_submitted_tick
    // would accidentally stall on the current frame instead of pacing by `max_in_flight` frames!
    // Also pace Metal 4 Present4 ticks so zero-draw boot/loading screens (where offscreen
    // last_submitted_tick stays constant) cannot overrun CPU-uploaded shared screen rings.
    const u32 clamped =
        std::clamp<u32>(max_in_flight, 1u, static_cast<u32>(frame_ticks.size() - 1u));
    const u32 slot = frame_tick_count % frame_ticks.size();
    frame_ticks[slot] = last_submitted_tick;
    present_frame_ticks[slot] = present_seq4;
    fi_offscreen_frame_ticks[slot] = last_fi_offscreen_ptick4;
    ++frame_tick_count;
    if (frame_tick_count > clamped) {
        const u32 target_slot = (frame_tick_count - 1u - clamped) % frame_ticks.size();
        const u64 target = frame_ticks[target_slot];
        if (target > 0 && !master_semaphore->IsFree(target)) {
            master_semaphore->Wait(target, WaitReason::LimitInFlight);
        }
        if (instance.IsMetal4Active()) {
            // Under decoupled Metal 4 async FI (SubmitFiOffscreen4), CB1 runs offscreen on q4
            // with zero drawable wait right after 3DS rendering; pacing its tick at depth
            // `clamped` keeps 2 full frames queued on q4 without letting EmuThread overrun by
            // 2.5 frames and stall inside Surface::RotateSlot(). Zero effect when FI is OFF.
            const u64 fi_target = fi_offscreen_frame_ticks[target_slot];
            if (fi_target > 0 && fi_target < last_fi_offscreen_ptick4 &&
                !IsPresentFree(fi_target)) {
                WaitPresent4(fi_target, WaitReason::LimitInFlight);
            } else if (target == last_submitted_tick) {
                const u32 present_clamped =
                    std::min<u32>(clamped + 1u, static_cast<u32>(present_frame_ticks.size() - 1u));
                if (frame_tick_count > present_clamped) {
                    const u32 pslot =
                        (frame_tick_count - 1u - present_clamped) % present_frame_ticks.size();
                    const u64 ptarget = present_frame_ticks[pslot];
                    if (ptarget > 0 && !IsPresentFree(ptarget)) {
                        WaitPresent4(ptarget, WaitReason::LimitInFlight);
                    }
                }
            }
        }
    }
}

} // namespace Metal
