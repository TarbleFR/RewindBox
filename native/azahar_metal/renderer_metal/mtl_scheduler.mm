// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CABase.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <chrono>
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <string>

#include "common/alignment.h"
#include "common/logging/log.h"
#include "common/scope_exit.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

namespace {

void RecordHazardPtr4(auto& table, u32& count, u32& overflow, const void* ptr,
                      u32 stages) noexcept {
    if (!ptr || stages == 0u || (overflow & stages) == stages) {
        return;
    }
    for (u32 i = 0; i < count; ++i) {
        if (table[i].tex_ptr == ptr) {
            table[i].stages |= stages;
            return;
        }
    }
    if (count >= static_cast<u32>(table.size())) {
        overflow |= stages;
        return;
    }
    table[count++] = {.tex_ptr = ptr, .stages = stages};
}

void RecordHazardTex4(auto& table, u32& count, u32& overflow, id<MTLTexture> tex,
                      u32 stages) noexcept {
    if (!tex || stages == 0u) {
        return;
    }
    RecordHazardPtr4(table, count, overflow, (__bridge const void*)tex, stages);
    if (id<MTLTexture> parent = tex.parentTexture) {
        RecordHazardPtr4(table, count, overflow, (__bridge const void*)parent, stages);
    }
}

u32 QueryHazardTex4(const auto& table, u32 count, u32 overflow, id<MTLTexture> const* texs,
                    u32 n) noexcept {
    u32 hit = overflow;
    if (!texs || n == 0u) {
        return hit;
    }
    for (u32 k = 0; k < n; ++k) {
        id<MTLTexture> tex = texs[k];
        if (!tex) {
            continue;
        }
        const void* p0 = (__bridge const void*)tex;
        id<MTLTexture> parent = tex.parentTexture;
        const void* p1 = parent ? (__bridge const void*)parent : nullptr;
        for (u32 i = 0; i < count; ++i) {
            if (table[i].tex_ptr == p0 || (p1 && table[i].tex_ptr == p1)) {
                hit |= table[i].stages;
            }
        }
    }
    return hit;
}

void ClearHazardStages4(auto& table, u32& count, u32& overflow, u32 cleared_stages) noexcept {
    if (cleared_stages == 0u) {
        return;
    }
    overflow &= ~cleared_stages;
    u32 dst = 0;
    for (u32 i = 0; i < count; ++i) {
        const u32 rem = table[i].stages & ~cleared_stages;
        if (rem != 0u) {
            table[dst].tex_ptr = table[i].tex_ptr;
            table[dst].stages = rem;
            ++dst;
        }
    }
    count = dst;
}

u32 UnionHazardStages4(const auto& table, u32 count, u32 overflow) noexcept {
    u32 mask = overflow;
    for (u32 i = 0; i < count; ++i) {
        mask |= table[i].stages;
    }
    return mask;
}

#if RB_HAS_METAL4_SDK
MTLStages ToMtlStages4(u32 mask) noexcept {
    MTLStages s = 0;
    if (mask & (1u << 0)) {
        s |= MTLStageFragment;
    }
    if (mask & (1u << 1)) {
        s |= (MTLStageDispatch | MTLStageBlit);
    }
    return s;
}
#endif

} // namespace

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
                    fs_arg_table = make_table(8, 9, 4);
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

bool Scheduler::SubmitPrePassUpload4(id<MTLTexture> dst,
                                     const std::function<void(id)>& encode_cb) {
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
            if (dst) {
                RecordHazardTex4(frag_dirty_writes4, frag_dirty_writes_count4,
                                 frag_dirty_overflow_stages4, dst, kWriteStageComputeBlit4);
            } else {
                frag_dirty_overflow_stages4 |= kWriteStageComputeBlit4;
            }
            pending_for_compute_blit4 |= kWriteStageComputeBlit4;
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
    ClearHazardTables4();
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
            if (probe_cb) {
                probe_cb(0.0, 0.0);
            }
            return;
        }
        id cb = (tick > 0) ? slots4[slot_idx].cmdbuf : present_slots4[slot_idx].cmdbuf;
        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)instance.GetCommandQueue4();
        if (!cb || !q4) {
            if (probe_cb) {
                probe_cb(0.0, 0.0);
            }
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

void Scheduler::MarkRenderWrite4(id<MTLTexture> tex0, id<MTLTexture> tex1) noexcept {
    if (!instance.IsMetal4Active()) {
        return;
    }
    pending_for_compute_blit4 |= kWriteStageFragment4;
    if (!tex0 && !tex1) {
        frag_dirty_overflow_stages4 |= kWriteStageFragment4;
        return;
    }
    if (tex0) {
        RecordHazardTex4(frag_dirty_writes4, frag_dirty_writes_count4, frag_dirty_overflow_stages4,
                         tex0, kWriteStageFragment4);
    }
    if (tex1) {
        RecordHazardTex4(frag_dirty_writes4, frag_dirty_writes_count4, frag_dirty_overflow_stages4,
                         tex1, kWriteStageFragment4);
    }
}

void Scheduler::MarkRenderReadOnly4(id<MTLTexture> tex) noexcept {
    if (!instance.IsMetal4Active() || !tex) {
        return;
    }
    pending_for_compute_blit4 |= kWriteStageFragment4;
    RecordHazardTex4(frag_pending_reads4, frag_pending_reads_count4, frag_reads_overflow_stages4,
                     tex, kWriteStageFragment4);
}

void Scheduler::NoteFragmentTextureRead4(id<MTLTexture> tex) noexcept {
    if (!instance.IsMetal4Active() || !tex) {
        return;
    }
    RecordHazardTex4(frag_pending_reads4, frag_pending_reads_count4, frag_reads_overflow_stages4,
                     tex, kWriteStageFragment4);
}

void Scheduler::MarkPresentReads4(id<MTLTexture> const* texs, u32 count,
                                  bool includes_compute_read) noexcept {
    if (!instance.IsMetal4Active()) {
        return;
    }
    const u32 read_stages = includes_compute_read
                                ? (kWriteStageFragment4 | kWriteStageComputeBlit4)
                                : kWriteStageFragment4;
    pending_for_compute_blit4 |= read_stages;
    bool any = false;
    if (texs) {
        for (u32 i = 0; i < count; ++i) {
            if (texs[i]) {
                RecordHazardTex4(frag_pending_reads4, frag_pending_reads_count4,
                                 frag_reads_overflow_stages4, texs[i], read_stages);
                any = true;
            }
        }
    }
    if (!any) {
        frag_reads_overflow_stages4 |= read_stages;
    }
}

void Scheduler::MarkComputeOrBlitWrite4() noexcept {
    if (!instance.IsMetal4Active()) {
        return;
    }
    frag_dirty_overflow_stages4 |= kWriteStageComputeBlit4;
    pending_for_compute_blit4 |= kWriteStageComputeBlit4;
}

void Scheduler::MarkGpuWrite4() noexcept {
    if (!instance.IsMetal4Active()) {
        return;
    }
    constexpr u32 kAllStages = kWriteStageFragment4 | kWriteStageComputeBlit4;
    frag_dirty_overflow_stages4 |= kAllStages;
    pending_for_compute_blit4 |= kAllStages;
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
        }
        if (pending_for_compute_blit4 != 0) {
            const MTLStages after_stages = ToMtlStages4(pending_for_compute_blit4);
            if (after_stages != 0) {
                [enc barrierAfterQueueStages:after_stages
                                beforeStages:(MTLStageDispatch | MTLStageBlit)
                           visibilityOptions:MTL4VisibilityOptionDevice];
            }
            // Do NOT clear frag_dirty_writes4: before:(Dispatch|Blit) does not synchronize future
            // MTLStageFragment consumers.
            pending_for_compute_blit4 = 0;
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
            if (gpu_probe_active && probe_compute_tag4[0] != '\0') {
                GpuProbeOp op{};
                std::snprintf(op.tag, sizeof(op.tag), "%s", probe_compute_tag4);
                probe_compute_tag4[0] = '\0';
                AttachPendingProbeOp4(op);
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
        if (!render_encoder) {
            return;
        }
        const u32 all_mask =
            UnionHazardStages4(frag_dirty_writes4, frag_dirty_writes_count4,
                               frag_dirty_overflow_stages4) |
            UnionHazardStages4(frag_pending_reads4, frag_pending_reads_count4,
                               frag_reads_overflow_stages4);
        if (all_mask != 0) {
            const MTLStages after_stages = ToMtlStages4(all_mask);
            if (after_stages != 0) {
                [(id<MTL4CommandEncoder>)render_encoder
                    barrierAfterQueueStages:after_stages
                               beforeStages:MTLStageFragment
                          visibilityOptions:MTL4VisibilityOptionDevice];
            }
            ClearHazardStages4(frag_dirty_writes4, frag_dirty_writes_count4,
                               frag_dirty_overflow_stages4, all_mask);
            ClearHazardStages4(frag_pending_reads4, frag_pending_reads_count4,
                               frag_reads_overflow_stages4, all_mask);
        }
    }
#else
    (void)render_encoder;
#endif
}

void Scheduler::EmitRenderPassEntryBarrier4(id render_encoder, id<MTLTexture> const* writes,
                                            u32 write_count, id<MTLTexture> const* reads,
                                            u32 read_count) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (!render_encoder) {
            return;
        }
        const u32 raw_waw =
            QueryHazardTex4(frag_dirty_writes4, frag_dirty_writes_count4,
                            frag_dirty_overflow_stages4, writes, write_count) |
            QueryHazardTex4(frag_dirty_writes4, frag_dirty_writes_count4,
                            frag_dirty_overflow_stages4, reads, read_count);
        const u32 war =
            QueryHazardTex4(frag_pending_reads4, frag_pending_reads_count4,
                            frag_reads_overflow_stages4, writes, write_count);
        if (raw_waw != 0) {
            const u32 combined = raw_waw | war;
            const MTLStages after_stages = ToMtlStages4(combined);
            if (after_stages != 0) {
                // PICA vertex shaders only read CPU-written shared vertex/uniform buffers,
                // allowing A18 Pro Vertex + Tiler stages of the next pass to overlap with prior
                // Fragment/Blit stages while ensuring L1/L2 visibility before Fragment runs.
                [(id<MTL4CommandEncoder>)render_encoder
                    barrierAfterQueueStages:after_stages
                               beforeStages:MTLStageFragment
                          visibilityOptions:MTL4VisibilityOptionDevice];
            }
            ClearHazardStages4(frag_dirty_writes4, frag_dirty_writes_count4,
                               frag_dirty_overflow_stages4, combined);
            ClearHazardStages4(frag_pending_reads4, frag_pending_reads_count4,
                               frag_reads_overflow_stages4, combined);
        } else if (war != 0) {
            const MTLStages after_stages = ToMtlStages4(war);
            if (after_stages != 0) {
                // Pure-WAR: enforce execution order only with zero L2 flush; keep
                // frag_dirty_writes4 intact for future RAW/WAW visibility barriers.
                [(id<MTL4CommandEncoder>)render_encoder
                    barrierAfterQueueStages:after_stages
                               beforeStages:MTLStageFragment
                          visibilityOptions:MTL4VisibilityOptionNone];
            }
            ClearHazardStages4(frag_pending_reads4, frag_pending_reads_count4,
                               frag_reads_overflow_stages4, war);
        }
        if (reads) {
            for (u32 i = 0; i < read_count; ++i) {
                if (reads[i]) {
                    NoteFragmentTextureRead4(reads[i]);
                }
            }
        }
    }
#else
    (void)render_encoder;
    (void)writes;
    (void)write_count;
    (void)reads;
    (void)read_count;
#endif
}

void Scheduler::EnsureFragmentTextureReadable4(id render_encoder, id<MTLTexture> tex) {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (!render_encoder || !tex) {
            return;
        }
        const u32 raw = QueryHazardTex4(frag_dirty_writes4, frag_dirty_writes_count4,
                                        frag_dirty_overflow_stages4, &tex, 1u);
        if (raw != 0) {
            const MTLStages after_stages = ToMtlStages4(raw);
            if (after_stages != 0) {
                [(id<MTL4CommandEncoder>)render_encoder
                    barrierAfterQueueStages:after_stages
                               beforeStages:MTLStageFragment
                          visibilityOptions:MTL4VisibilityOptionDevice];
            }
            ClearHazardStages4(frag_dirty_writes4, frag_dirty_writes_count4,
                               frag_dirty_overflow_stages4, raw);
            ClearHazardStages4(frag_pending_reads4, frag_pending_reads_count4,
                               frag_reads_overflow_stages4, raw);
        }
        NoteFragmentTextureRead4(tex);
    }
#else
    (void)render_encoder;
    (void)tex;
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
                                  NSString* label,
                                  id<MTLSharedEvent> wait_fi_event,
                                  u64 wait_fi_val,
                                  bool is_3ds_commit) {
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
                master_semaphore->MakeCommitOptions4(0, true, is_3ds_commit));
            if (wait_consumed_event && wait_consumed_val > 0 &&
                wait_consumed_event.signaledValue < wait_consumed_val) {
                [q4 waitForEvent:wait_consumed_event value:wait_consumed_val];
            }
            if (wait_fi_event && wait_fi_val > 0 &&
                wait_fi_event.signaledValue < wait_fi_val) {
                [q4 waitForEvent:wait_fi_event value:wait_fi_val];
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
    (void)wait_fi_event;
    (void)wait_fi_val;
    (void)is_3ds_commit;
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
    {
        std::scoped_lock lock{submit_mutex};
        const bool present_done = IsPresentFree(present_seq4);
        const bool prepass_done =
            !prepass_event4 || prepass_event4.signaledValue >= prepass_seq4;
        if (active_slot4_idx < 0 && last_submitted_tick == wait_tick && present_done &&
            prepass_done) {
            ClearHazardTables4();
        }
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
    {
        std::scoped_lock lock{submit_mutex};
        if (active_slot4_idx < 0 && last_submitted_tick == wait_tick &&
            present_seq4 == wait_present4 && prepass_seq4 == wait_prepass4) {
            ClearHazardTables4();
        }
    }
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
        if (instance.IsMetal4Active()) {
            // Wait on the later offscreen FI/compose tick FIRST: since `fi_target` follows
            // `target` on q4, the subsequent `IsFree(target)` check is already satisfied,
            // collapsing two serial sync waits per frame into a single wait.
            const u64 fi_target = fi_offscreen_frame_ticks[target_slot];
            if (fi_target > 0 && fi_target < last_fi_offscreen_ptick4) {
                if (!IsPresentFree(fi_target)) {
                    WaitPresent4(fi_target, WaitReason::LimitInFlight);
                }
                if (target > 0 && !master_semaphore->IsFree(target)) {
                    master_semaphore->Wait(target, WaitReason::LimitInFlight);
                }
            } else {
                if (target > 0 && !master_semaphore->IsFree(target)) {
                    master_semaphore->Wait(target, WaitReason::LimitInFlight);
                }
                if (target == last_submitted_tick) {
                    const u32 present_clamped = std::min<u32>(
                        clamped + 1u, static_cast<u32>(present_frame_ticks.size() - 1u));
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
        } else if (target > 0 && !master_semaphore->IsFree(target)) {
            master_semaphore->Wait(target, WaitReason::LimitInFlight);
        }
    }
}

namespace {

void EmitGpuProbeLocked(auto& state) {
    if (!state || !state->closed || state->emitted || state->pending_ops != 0 || !state->instance) {
        return;
    }
    state->emitted = true;
    std::vector<std::pair<double, double>> intervals;
    intervals.reserve(state->ops.size());
    double sum_pass_ms = 0.0;
    double min_s = 0.0;
    double max_e = 0.0;
    for (const auto& op : state->ops) {
        if (op.end_s > op.start_s && op.start_s > 0.0) {
            if (min_s == 0.0 || op.start_s < min_s) min_s = op.start_s;
            if (op.end_s > max_e) max_e = op.end_s;
            bool dup = false;
            for (const auto& iv : intervals) {
                if (iv.first == op.start_s && iv.second == op.end_s) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                intervals.emplace_back(op.start_s, op.end_s);
                sum_pass_ms += (op.end_s - op.start_s) * 1000.0;
            }
        }
    }
    const double wall_ms = (max_e > min_s && min_s > 0.0) ? ((max_e - min_s) * 1000.0) : 0.0;
    char hdr[256];
    std::snprintf(hdr, sizeof(hdr),
                  "frame=%s f=%llu ops=%zu sum_ms=%.3f wall_ms=%.3f g3_prev=%.2f gfi_prev=%.2f",
                  state->label.c_str(), static_cast<unsigned long long>(state->frame_num),
                  state->ops.size(), sum_pass_ms, wall_ms, state->prev_g3_ms, state->prev_gfi_ms);
    state->instance->EmitDiagnostic("rb-metal-gpuprof", hdr);

    for (std::size_t i = 0; i < state->ops.size(); ++i) {
        const auto& op = state->ops[i];
        const double ms =
            (op.end_s > op.start_s && op.start_s > 0.0) ? ((op.end_s - op.start_s) * 1000.0) : 0.0;
        if (op.draws == 0 && ms < 0.05 && std::strcmp(op.tag, "shw") != 0) {
            continue;
        }
        char line[1024];
        const double rel_s =
            (op.start_s > 0.0 && min_s > 0.0) ? ((op.start_s - min_s) * 1000.0) : 0.0;
        const double rel_e =
            (op.end_s > 0.0 && min_s > 0.0) ? ((op.end_s - min_s) * 1000.0) : 0.0;
        int pos = std::snprintf(
            line, sizeof(line),
            "#%02zu %s %ux%u(%ux%u) fmt=%u la=%s sa=%s%s%s%s d=%u v=%u lit=%u sh2=%u cube=%u "
            "fog=%u pt=%u pm=%u p2a=%u at=%u bl=%u fbf=%u dw=%u ms=%.3f[%.2f..%.2f]",
            i, op.tag, op.w, op.h, op.full_w, op.full_h, op.color_fmt, op.la, op.sa,
            op.trimmed ? " trim" : "", op.memless ? " ml" : "", op.full_clear_dc ? " fcdc" : "",
            op.draws, op.verts, op.lit_draws, op.sh2_draws, op.cube_draws, op.fog_draws, op.pt_draws,
            op.pmask_draws, op.p2a_draws, op.atst_draws, op.blend_draws, op.fbf_draws, op.dw_draws,
            ms, rel_s, rel_e);
        auto append_fmt = [&](auto&&... args) {
            if (pos <= 0 || static_cast<std::size_t>(pos) >= sizeof(line) - 1u) {
                return;
            }
            const std::size_t rem = sizeof(line) - static_cast<std::size_t>(pos);
            const int w = std::snprintf(line + pos, rem, args...);
            if (w > 0) {
                pos += static_cast<int>(std::min<std::size_t>(static_cast<std::size_t>(w), rem - 1u));
            }
        };
        if (op.color_addr != 0u || op.depth_addr != 0u) {
            append_fmt(" c=%08x d=%08x", op.color_addr, op.depth_addr);
        }
        if (op.note[0] != '\0') {
            append_fmt(" %s", op.note);
        }
        if (op.top_count > 0) {
            append_fmt(" top=");
            for (u32 t = 0; t < op.top_count && pos > 0 && static_cast<std::size_t>(pos) + 64 < sizeof(line);
                 ++t) {
                const auto& sh = op.top[t];
                char fl[10];
                int fi = 0;
                if (sh.flags & 1u) fl[fi++] = 'L';
                if (sh.flags & 2u) fl[fi++] = 'S';
                if (sh.flags & 4u) fl[fi++] = 'C';
                if (sh.flags & 8u) fl[fi++] = 'F';
                if (sh.flags & 16u) fl[fi++] = 'P';
                if (sh.flags & 32u) fl[fi++] = 'M';
                if (sh.flags & 64u) fl[fi++] = 'A';
                if (sh.flags & 128u) fl[fi++] = 'B';
                fl[fi] = '\0';
                append_fmt("%s%016" PRIx64 ":%u:%u:m%x:%s", (t == 0) ? "" : ",", sh.fs_hash,
                           sh.draws, sh.verts, static_cast<unsigned>(sh.tex_mask), fl);
            }
        }
        state->instance->EmitDiagnostic("rb-metal-gpuprof", line);
    }
}

} // namespace

void Scheduler::BeginGpuProbeFrame(const char* label, u64 frame_num, double prev_g3_ms,
                                   double prev_gfi_ms) {
    if (!instance.IsMetal4Active() || gpu_probe_active) {
        return;
    }
    Flush();
    auto state = std::make_shared<ProbeFrameState>();
    state->instance = &instance;
    state->label = label ? label : "frame";
    state->frame_num = frame_num;
    state->prev_g3_ms = prev_g3_ms;
    state->prev_gfi_ms = prev_gfi_ms;
    state->ops.reserve(48);
    probe_state = std::move(state);
    probe_compute_tag4[0] = '\0';
    gpu_probe_active = true;
}

void Scheduler::AttachPendingProbeOp4(const GpuProbeOp& op) {
    if (!gpu_probe_active || !probe_state) {
        return;
    }
    auto state = probe_state;
    std::size_t idx = 0;
    {
        std::scoped_lock lk{state->mutex};
        idx = state->ops.size();
        state->ops.push_back(op);
        ++state->pending_ops;
    }
    auto prev_cb = std::move(pending_probe_cb4);
    pending_probe_cb4 = [state, idx, prev_cb = std::move(prev_cb)](double s, double e) mutable {
        if (prev_cb) {
            prev_cb(s, e);
        }
        std::scoped_lock lk{state->mutex};
        if (idx < state->ops.size()) {
            state->ops[idx].start_s = s;
            state->ops[idx].end_s = e;
        }
        if (state->pending_ops > 0) {
            --state->pending_ops;
        }
        EmitGpuProbeLocked(state);
    };
}

void Scheduler::RecordAndFlushProbeOp4(const GpuProbeOp& op) {
    if (!gpu_probe_active || !probe_state) {
        return;
    }
    AttachPendingProbeOp4(op);
    if (!is_submitting) {
        Flush();
    }
}

u32 Scheduler::GpuProbeOpCount() const noexcept {
    if (!gpu_probe_active || !probe_state) {
        return 0u;
    }
    std::scoped_lock lk{probe_state->mutex};
    return static_cast<u32>(probe_state->ops.size());
}

void Scheduler::EndGpuProbeFrame() {
    if (!gpu_probe_active) {
        return;
    }
    gpu_probe_active = false;
    probe_compute_tag4[0] = '\0';
    if (!is_submitting) {
        Flush();
    }
    auto state = std::move(probe_state);
    if (state) {
        std::scoped_lock lk{state->mutex};
        state->closed = true;
        EmitGpuProbeLocked(state);
    }
}

} // namespace Metal
