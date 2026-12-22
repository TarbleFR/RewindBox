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
#include <utility>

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

// Temporary 1-frame Metal 4 GPU pass attribution probe v2 post-rc65 (revert after measurement).
struct GpuProbeOp {
    char tag[16]{};
    char fmt[8]{};
    u32 w{0};
    u32 h{0};
    u32 copy_w{0};
    u32 copy_h{0};
    u32 draws{0};
    u32 verts{0};
    u32 lit{0};
    u8 max_lights{0};
    u32 sh2{0};
    u32 fog{0};
    u32 dmap{0};
    u32 at{0};
    u32 bl{0};
    u32 fbf{0};
    u32 pmask{0};
    u32 dw{0};
    u32 zwr{0};
    char c_ls[3]{"--"};
    char d_ls[3]{"--"};
    char s_ls[3]{"--"};
    u8 split_why{0};
    double gpu_start_s{0.0};
    double gpu_end_s{0.0};
    double gpu_ms{0.0};
};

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
    void FlushAndWait(WaitReason reason = WaitReason::Other);

    /// Commits the current command buffer and waits for full GPU & completion-handler drain
    /// (used at teardown, pause/background suspension, surface reset, and memory warnings).
    void Finish();

    /// Waits for any worker activity (no-op in direct low-latency encoding mode).
    void WaitWorker() {}

    /// Waits until the GPU passes the specified timeline tick.
    void Wait(u64 tick, WaitReason reason = WaitReason::Other);

    /// Checks if a Metal 4 present-queue event tick has completed on GPU.
    [[nodiscard]] bool IsPresentFree(u64 ptick) const noexcept;
    void WaitPresent4(u64 ptick, WaitReason reason = WaitReason::Other);
    [[nodiscard]] u64 NextPresentTick4() const noexcept { return present_seq4 + 1u; }
    [[nodiscard]] u64 LastPresentTick4() const noexcept { return present_seq4; }
    [[nodiscard]] double ConsumePresentSlotWaitMs() noexcept {
        return std::exchange(last_present_slot_wait_ms, 0.0);
    }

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
        return active_cmdbuf != nil || active_slot4_idx >= 0;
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

    [[nodiscard]] bool IsSubmitting() const noexcept {
        return is_submitting;
    }

    void SetBackgrounded(bool bg) noexcept {
        backgrounded.store(bg, std::memory_order_release);
        if (bg) {
            next_present_time = 0.0;
        }
    }

    [[nodiscard]] bool IsBackgrounded() const noexcept {
        return backgrounded.load(std::memory_order_acquire);
    }

#ifdef __OBJC__
    /// Returns the active command buffer, allocating a new one lazily if needed.
    id<MTLCommandBuffer> CommandBuffer();

    /// Returns the active Metal 4 command buffer, beginning a pooled allocator/cmdbuf if needed.
    id CommandBuffer4();

    /// Reusable Metal 4 argument tables & inline shared buffer ring (replaces set*Bytes).
    id VsArgTable() const noexcept { return vs_arg_table; }
    id FsArgTable() const noexcept { return fs_arg_table; }
    id CsArgTable() const noexcept { return cs_arg_table; }
    id PresentVsArgTable() const noexcept { return present_vs_arg_table; }
    id PresentFsArgTable() const noexcept { return present_fs_arg_table; }
    id PresentCsArgTable() const noexcept { return present_cs_arg_table; }
    std::pair<u64, void*> AllocateInline4(u32 size, u32 align = 16);

    /// Unified Metal 4 compute/blit encoder helpers with granular queue-stage barriers.
    id BeginComputeOrBlit4(NSString* label);
    void EndComputeOrBlit4(id encoder);
    void MarkRenderWrite4() noexcept { pending_write_stages4 |= kWriteStageFragment4; }
    void MarkComputeOrBlitWrite4() noexcept { pending_write_stages4 |= kWriteStageComputeBlit4; }
    void MarkGpuWrite4() noexcept {
        pending_write_stages4 |= (kWriteStageFragment4 | kWriteStageComputeBlit4);
    }
    void EmitRenderPassEntryBarrier4(id render_encoder);

    /// Commits the current command buffer after scheduling drawable presentation.
    void FlushAndPresent(id<CAMetalDrawable> drawable, double pace_period_s = 0.0);

    /// Submits a dedicated presentation command buffer ahead of an uncommitted active render
    /// pass (Series 16 Metal native equivalent: keeps the open TBDR pass alive across Present
    /// without storing/reloading 86+ MiB of x10 attachments!).
    /// Caller MUST guarantee `!HasPrePassCommands()` and that no presented texture is attached
    /// to the open render pass.
    void PresentWithoutEndingPass(id<CAMetalDrawable> drawable,
                                  const std::function<void(id)>& encode_present,
                                  double pace_period_s = 0.0);

    /// Submits a dedicated presentation/enhance sub-command buffer (used by opt-in
    /// Frame Interpolation split 3-CB pacing: offscreen flow/FI, mid drawable, native drawable).
    /// When `drawable == nil`, commits offscreen work immediately without touching swapchain.
    void PresentSubBuffer(id<CAMetalDrawable> drawable,
                          const std::function<void(id)>& encode_cb,
                          double min_duration_s,
                          NSString* label);

    /// Submits offscreen Frame Interpolation work (CB1) on Metal 4 main queue `q4` with
    /// optional GPU-to-GPU wait on a snapshot's consumed event and cross-queue signal on
    /// `signal_ready_event`. Never touches CAMetalLayer/drawables; returns the `present_event4`
    /// tick for 3DS source-texture lifetime tracking (0 if skipped/backgrounded).
    u64 SubmitFiOffscreen4(const std::function<void(id)>& encode_cb,
                           id<MTLSharedEvent> wait_consumed_event,
                           u64 wait_consumed_val,
                           id<MTLSharedEvent> signal_ready_event,
                           u64 signal_ready_val,
                           NSString* label);

    /// Tracks textures read or written in the currently open uncommitted Metal 4 command buffer
    /// so unrelated `Surface::Upload()` calls can be submitted ahead of the open render pass
    /// without closing and splitting a high-res TBDR pass.
    void NoteTextureTouchedInCb4(id<MTLTexture> tex) noexcept;
    [[nodiscard]] bool IsTextureTouchedInCb4(id<MTLTexture> tex) const noexcept;
    bool SubmitPrePassUpload4(const std::function<void(id)>& encode_cb);
#endif

    // Temporary 1-frame Metal 4 GPU pass attribution probe v2 (zero overhead when inactive).
    [[nodiscard]] bool IsGpuProbeActive() const noexcept { return gpu_probe_active; }
    void BeginGpuProbeFrame(u64 frame_idx, double trigger_util, u32 trigger_sh2);
    void EndGpuProbeFrame();
    void RecordAndFlushProbeOp4(const GpuProbeOp& op);
    void NoteProbeComputeSize4(u32 w, u32 h, u32 copy_w = 0, u32 copy_h = 0) noexcept {
        if (gpu_probe_active) {
            probe_compute_w4 = w;
            probe_compute_h4 = h;
            probe_compute_cw4 = copy_w;
            probe_compute_ch4 = copy_h;
        }
    }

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
    std::array<u64, 8> present_frame_ticks{};
    std::array<u64, 8> fi_offscreen_frame_ticks{};
    u32 frame_tick_count{0};
    u64 last_fi_offscreen_ptick4{0};
    bool has_pre_pass_commands{false};
    bool is_submitting{false};
    double next_present_time{0.0};
    double last_present_slot_wait_ms{0.0};
    std::atomic<bool> backgrounded{false};
    std::atomic<u32> present_error_log_count{0};

    // Temporary 1-frame Metal 4 GPU pass attribution probe v2 state.
    struct GpuProbeSession {
        static constexpr std::size_t kMaxOps = 128;
        u64 frame_idx{0};
        double trigger_util{0.0};
        u32 trigger_sh2{0};
        std::array<GpuProbeOp, kMaxOps> ops{};
        u32 op_count{0};
        bool truncated{false};
        std::atomic<u32> pending{1};
    };
    static void EmitGpuProbeSummary(const Instance& inst, const GpuProbeSession& session);
    bool gpu_probe_active{false};
    std::shared_ptr<GpuProbeSession> gpu_probe_session;
    std::function<void(double, double)> pending_probe_cb4;
    char probe_compute_tag4[16]{};
    u32 probe_compute_w4{0};
    u32 probe_compute_h4{0};
    u32 probe_compute_cw4{0};
    u32 probe_compute_ch4{0};

    static constexpr u32 kCmdSlotCount4 = 16;
    static constexpr u32 kPresentSlotCount4 = 8;
    static constexpr u32 kPrePassSlotCount4 = 32;
    static constexpr u32 kTouchedTexCap4 = 64;
    static constexpr u32 kInlineRingSize4 = 4u * 1024u * 1024u;
    static constexpr u32 kWriteStageFragment4 = 1u << 0;
    static constexpr u32 kWriteStageComputeBlit4 = 1u << 1;
    int active_slot4_idx{-1};
    u32 slot4_cursor{0};
    u32 present_slot4_cursor{0};
    u64 present_seq4{0};
    u32 prepass_slot4_cursor{0};
    u64 prepass_seq4{0};
    std::array<const void*, kTouchedTexCap4> cb_touched_tex_ptrs{};
    u32 cb_touched_tex_count{0};
    bool cb_touched_tex_overflow{false};
    u32 inline_cursor4{0};
    std::array<u64, 4> inline_quarter_ticks4{0, 0, 0, 0};
    u8* inline_mapped4{nullptr};
    u32 pending_write_stages4{0};

#ifdef __OBJC__
    struct CmdSlot4 {
        id allocator{nil};
        id cmdbuf{nil};
        u64 tick{0};
    };
    int AcquireSlot4();
    int AcquirePresentSlot4();
    int AcquirePrePassSlot4();
    void ResetTouchedTextures4() noexcept {
        cb_touched_tex_count = 0;
        cb_touched_tex_overflow = false;
    }
    double ComputePacedPresentTime(double pace_period_s) noexcept;
    void CommitSlot4(int slot_idx, u64 tick, id<CAMetalDrawable> drawable,
                     double pace_period_s = 0.0);
    void DiscardActiveSlot4();

    id<MTLCommandBuffer> active_cmdbuf{nil};
    id<MTLCommandBuffer> last_present_cmdbuf{nil};
    std::array<CmdSlot4, kCmdSlotCount4> slots4{};
    std::array<CmdSlot4, kPresentSlotCount4> present_slots4{};
    std::array<CmdSlot4, kPrePassSlotCount4> prepass_slots4{};
    id<MTLSharedEvent> present_event4{nil};
    id<MTLSharedEvent> prepass_event4{nil};
    id vs_arg_table{nil};
    id fs_arg_table{nil};
    id cs_arg_table{nil};
    id present_vs_arg_table{nil};
    id present_fs_arg_table{nil};
    id present_cs_arg_table{nil};
    id<MTLBuffer> inline_ring_buf4{nil};
#else
    void* active_cmdbuf{nullptr};
    void* last_present_cmdbuf{nullptr};
#endif
};

} // namespace Metal
