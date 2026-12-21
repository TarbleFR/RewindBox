// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CABase.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <chrono>
#include <string>

#include "common/alignment.h"
#include "common/logging/log.h"
#include "common/scope_exit.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_scheduler.h"

namespace Metal {

// Temporary targeted Metal 4 hardware GPU pass attribution state (EmuThread-only, zero cross-thread
// sharing; remove after iPhone measurement).
struct Scheduler::TsDiagState4 {
    static constexpr u32 kTotalSlots = kCmdSlotCount4 + kPresentSlotCount4;
    static constexpr u32 kMaxSpans = 64;
    static constexpr u32 kEntriesPerSlot = kMaxSpans * 2;
    static_assert(kEntriesPerSlot <= 254, "ts_cursor/indices fit in u8 without wrap");
    struct Span {
        u8 stage{0};
        u8 start_idx{0};
        u8 end_idx{0};
    };
    struct Slot {
        std::array<Span, kMaxSpans> spans{};
        u8 span_count{0};
        u8 ts_cursor{0};
        u8 open_stage{0};
        bool open{false};
        bool pending_resolve{false};
    };
    id heap{nil};
    u64 freq{0};
    std::array<Slot, kTotalSlots> slots{};
};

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

                    // Temporary targeted hardware GPU timestamp counter heap (zero stall, never
                    // fails init; remove after iPhone pass attribution measurement).
                    if ([dev respondsToSelector:@selector(queryTimestampFrequency)]) {
                        const u64 freq = static_cast<u64>([dev queryTimestampFrequency]);
                        if (freq > 0u) {
                            MTL4CounterHeapDescriptor* chd =
                                [[MTL4CounterHeapDescriptor alloc] init];
                            chd.type = MTL4CounterHeapTypeTimestamp;
                            chd.count =
                                TsDiagState4::kTotalSlots * TsDiagState4::kEntriesPerSlot;
                            NSError* ch_err = nil;
                            id<MTL4CounterHeap> heap =
                                [dev newCounterHeapWithDescriptor:chd error:&ch_err];
                            if (heap) {
                                if ([heap conformsToProtocol:@protocol(MTLAllocation)]) {
                                    instance.RegisterAllocation(heap);
                                }
                                ts_diag4 = std::make_unique<TsDiagState4>();
                                ts_diag4->heap = heap;
                                ts_diag4->freq = freq;
                            }
                        }
                    }
                }
            }
        }
    }
#endif
}

Scheduler::~Scheduler() {
    Finish();
    @autoreleasepool {
        if (ts_diag4) {
            if (ts_diag4->heap) {
                if ([ts_diag4->heap conformsToProtocol:@protocol(MTLAllocation)]) {
                    instance.UnregisterAllocation(ts_diag4->heap);
                    instance.CommitResidencyIfNeeded();
                }
                ts_diag4->heap = nil;
            }
            ts_diag4.reset();
        }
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
            PrepareSlotTimestamps4(static_cast<u32>(idx));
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
            PrepareSlotTimestamps4(kCmdSlotCount4 + static_cast<u32>(idx));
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
        const int idx = static_cast<int>(prepass_slot4_cursor++ % kPrePassSlotCount4);
        auto& slot = prepass_slots4[idx];
        if (slot.tick > 0 && prepass_event4 && prepass_event4.signaledValue < slot.tick) {
            const auto t0 = std::chrono::steady_clock::now();
            [prepass_event4 waitUntilSignaledValue:slot.tick timeoutMS:5000];
            const auto dt_ns = static_cast<u64>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now() - t0)
                    .count());
            instance.Metrics().RecordSyncWait(WaitReason::CmdSlot4, dt_ns);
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

void Scheduler::ResolveSlotTimestamps4(u32 flat_slot) {
#if RB_HAS_METAL4_SDK
    if (!ts_diag4 || !ts_diag4->heap || ts_diag4->freq == 0 ||
        flat_slot >= TsDiagState4::kTotalSlots) {
        return;
    }
    auto& st = ts_diag4->slots[flat_slot];
    if (!st.pending_resolve) {
        return;
    }
    st.pending_resolve = false;
    st.open = false;
    if (@available(iOS 26.0, *)) {
        if (st.ts_cursor > 0 && st.span_count > 0) {
            @autoreleasepool {
                const NSUInteger base =
                    static_cast<NSUInteger>(flat_slot) * TsDiagState4::kEntriesPerSlot;
                NSData* data = [(id<MTL4CounterHeap>)ts_diag4->heap
                    resolveCounterRange:NSMakeRange(base, st.ts_cursor)];
                if (data &&
                    data.length >=
                        static_cast<NSUInteger>(st.ts_cursor) * sizeof(MTL4TimestampHeapEntry)) {
                    const auto* entries =
                        reinterpret_cast<const MTL4TimestampHeapEntry*>(data.bytes);
                    const double ticks_to_ns = 1.0e9 / static_cast<double>(ts_diag4->freq);
                    auto& metrics = instance.Metrics();
                    for (u32 i = 0; i < st.span_count; ++i) {
                        const auto& sp = st.spans[i];
                        if (sp.start_idx < st.ts_cursor && sp.end_idx < st.ts_cursor &&
                            sp.stage < LiveMetrics::kGpuStage4Count) {
                            const u64 t0 = entries[sp.start_idx].timestamp;
                            const u64 t1 = entries[sp.end_idx].timestamp;
                            if (t0 != 0 && t1 > t0) {
                                const u64 dt_ns =
                                    static_cast<u64>(static_cast<double>(t1 - t0) * ticks_to_ns);
                                metrics.gpu_stage_ns[sp.stage].fetch_add(
                                    dt_ns, std::memory_order_relaxed);
                                metrics.gpu_stage_count[sp.stage].fetch_add(
                                    1, std::memory_order_relaxed);
                            }
                        }
                    }
                }
            }
        }
    }
    st.span_count = 0;
    st.ts_cursor = 0;
#else
    (void)flat_slot;
#endif
}

void Scheduler::PrepareSlotTimestamps4(u32 flat_slot) {
#if RB_HAS_METAL4_SDK
    if (!ts_diag4 || !ts_diag4->heap || flat_slot >= TsDiagState4::kTotalSlots) {
        return;
    }
    ResolveSlotTimestamps4(flat_slot);
    ts_diag4->slots[flat_slot] = TsDiagState4::Slot{};
    if (@available(iOS 26.0, *)) {
        const NSUInteger base =
            static_cast<NSUInteger>(flat_slot) * TsDiagState4::kEntriesPerSlot;
        [(id<MTL4CounterHeap>)ts_diag4->heap
            invalidateCounterRange:NSMakeRange(base, TsDiagState4::kEntriesPerSlot)];
    }
#else
    (void)flat_slot;
#endif
}

void Scheduler::ResolveReadyTimestamps4(bool force_all) {
#if RB_HAS_METAL4_SDK
    if (!ts_diag4 || !ts_diag4->heap || ts_diag4->freq == 0) {
        return;
    }
    master_semaphore->Refresh();
    for (u32 s = 0; s < kCmdSlotCount4; ++s) {
        if (ts_diag4->slots[s].pending_resolve &&
            (force_all || (slots4[s].tick > 0 && master_semaphore->IsFree(slots4[s].tick)))) {
            ResolveSlotTimestamps4(s);
        }
    }
    for (u32 p = 0; p < kPresentSlotCount4; ++p) {
        const u32 flat = kCmdSlotCount4 + p;
        if (ts_diag4->slots[flat].pending_resolve &&
            (force_all || (present_slots4[p].tick > 0 && IsPresentFree(present_slots4[p].tick)))) {
            ResolveSlotTimestamps4(flat);
        }
    }
#else
    (void)force_all;
#endif
}

int Scheduler::BeginStageOnSlot4(u32 flat_slot, id cb4, GpuStage4 stage) {
#if RB_HAS_METAL4_SDK
    if (!ts_diag4 || !ts_diag4->heap || !cb4 || flat_slot >= TsDiagState4::kTotalSlots) {
        return -1;
    }
    auto& st = ts_diag4->slots[flat_slot];
    if (st.open || st.span_count >= TsDiagState4::kMaxSpans ||
        static_cast<u32>(st.ts_cursor) + 2u > TsDiagState4::kEntriesPerSlot) {
        return -1;
    }
    if (@available(iOS 26.0, *)) {
        const u8 start_idx = st.ts_cursor;
        st.ts_cursor = static_cast<u8>(st.ts_cursor + 2u);
        const NSUInteger heap_idx =
            static_cast<NSUInteger>(flat_slot) * TsDiagState4::kEntriesPerSlot + start_idx;
        [(id<MTL4CommandBuffer>)cb4 writeTimestampIntoHeap:(id<MTL4CounterHeap>)ts_diag4->heap
                                                   atIndex:heap_idx];
        st.open = true;
        st.open_stage = static_cast<u8>(stage);
        return static_cast<int>(start_idx);
    }
#else
    (void)flat_slot;
    (void)cb4;
    (void)stage;
#endif
    return -1;
}

void Scheduler::EndStageOnSlot4(u32 flat_slot, id cb4, int token, bool record) {
#if RB_HAS_METAL4_SDK
    if (token < 0 || !ts_diag4 || !ts_diag4->heap || flat_slot >= TsDiagState4::kTotalSlots) {
        return;
    }
    auto& st = ts_diag4->slots[flat_slot];
    if (!st.open) {
        return;
    }
    st.open = false;
    if (!record || !cb4) {
        return;
    }
    if (@available(iOS 26.0, *)) {
        const u8 start_idx = static_cast<u8>(token);
        const u8 end_idx = static_cast<u8>(start_idx + 1u);
        if (end_idx < TsDiagState4::kEntriesPerSlot && st.span_count < TsDiagState4::kMaxSpans) {
            const NSUInteger heap_idx =
                static_cast<NSUInteger>(flat_slot) * TsDiagState4::kEntriesPerSlot + end_idx;
            [(id<MTL4CommandBuffer>)cb4 writeTimestampIntoHeap:(id<MTL4CounterHeap>)ts_diag4->heap
                                                       atIndex:heap_idx];
            st.spans[st.span_count++] = TsDiagState4::Span{st.open_stage, start_idx, end_idx};
        }
    }
#else
    (void)flat_slot;
    (void)cb4;
    (void)token;
    (void)record;
#endif
}

int Scheduler::BeginGpuStage4(GpuStage4 stage) {
    if (active_slot4_idx < 0) {
        return -1;
    }
    return BeginStageOnSlot4(static_cast<u32>(active_slot4_idx),
                             slots4[active_slot4_idx].cmdbuf, stage);
}

void Scheduler::EndGpuStage4(int token, bool record) {
    if (token < 0 || active_slot4_idx < 0) {
        return;
    }
    EndStageOnSlot4(static_cast<u32>(active_slot4_idx), slots4[active_slot4_idx].cmdbuf, token,
                    record);
}

int Scheduler::BeginPresentGpuStage4(GpuStage4 stage) {
    if (active_present_slot4_idx < 0) {
        return -1;
    }
    return BeginStageOnSlot4(kCmdSlotCount4 + static_cast<u32>(active_present_slot4_idx),
                             present_slots4[active_present_slot4_idx].cmdbuf, stage);
}

void Scheduler::EndPresentGpuStage4(int token, bool record) {
    if (token < 0 || active_present_slot4_idx < 0) {
        return;
    }
    EndStageOnSlot4(kCmdSlotCount4 + static_cast<u32>(active_present_slot4_idx),
                    present_slots4[active_present_slot4_idx].cmdbuf, token, record);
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
            if (ts_diag4 && static_cast<u32>(active_slot4_idx) < kCmdSlotCount4) {
                ts_diag4->slots[active_slot4_idx] = TsDiagState4::Slot{};
            }
            active_blit_ts_token4 = -1;
            id cb = slots4[active_slot4_idx].cmdbuf;
            if (cb) {
                [(id<MTL4CommandBuffer>)cb endCommandBuffer];
            }
            active_slot4_idx = -1;
        }
    }
#endif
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
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (slot_idx < 0) return;
        id cb = (tick > 0) ? slots4[slot_idx].cmdbuf : present_slots4[slot_idx].cmdbuf;
        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)instance.GetCommandQueue4();
        if (!cb || !q4) return;
        if (tick > 0) {
            const auto t0 = std::chrono::steady_clock::now();
            [(id<MTL4CommandBuffer>)cb endCommandBuffer];
            const auto t1 = std::chrono::steady_clock::now();
            instance.CommitResidencyIfNeeded();
            const auto t2 = std::chrono::steady_clock::now();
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
            master_semaphore->SignalOnQueue4(q4, tick);
            slots4[slot_idx].tick = tick;
            ResetTouchedTextures4();
            if (ts_diag4 && static_cast<u32>(slot_idx) < kCmdSlotCount4) {
                auto& tst = ts_diag4->slots[slot_idx];
                tst.open = false;
                tst.pending_resolve = (tst.span_count > 0);
            }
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
    }
#else
    (void)slot_idx;
    (void)tick;
    (void)drawable;
    (void)pace_period_s;
#endif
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
        const int ts_tok = BeginGpuStage4(GpuStage4::BlitCompute);
        id<MTL4ComputeCommandEncoder> enc = [(id<MTL4CommandBuffer>)cb computeCommandEncoder];
        if (!enc) {
            EndGpuStage4(ts_tok, false);
            return nil;
        }
        active_blit_ts_token4 = ts_tok;
        if (label) {
            enc.label = label;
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
            EndGpuStage4(active_blit_ts_token4, true);
            active_blit_ts_token4 = -1;
            MarkComputeOrBlitWrite4();
            NoteNonPassCommand();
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
            active_present_slot4_idx = p_idx;
            {
                SCOPE_EXIT({ active_present_slot4_idx = -1; });
                if (encode_cb) {
                    encode_cb(p_cb);
                }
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
            if (ts_diag4 && static_cast<u32>(p_idx) < kPresentSlotCount4) {
                auto& tst = ts_diag4->slots[kCmdSlotCount4 + static_cast<u32>(p_idx)];
                tst.open = false;
                tst.pending_resolve = (tst.span_count > 0);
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
    ResolveReadyTimestamps4(true);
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
    ResolveReadyTimestamps4();
}

} // namespace Metal
