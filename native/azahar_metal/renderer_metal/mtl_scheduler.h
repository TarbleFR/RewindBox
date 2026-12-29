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
#include <string>
#include <utility>
#include <vector>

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

// Temporary rc93 per-pass Metal 4 GPU attribution probe (revert after Seg 96 measurement).
struct GpuProbeTopShader {
    u64 fs_hash{0};
    u32 draws{0};
    u32 verts{0};
    u8 flags{0}; // bit0=lit, bit1=sh2, bit2=cube, bit3=fog, bit4=pt, bit5=pmask, bit6=atst, bit7=blend
    u8 tex_mask{0};
};

struct GpuProbeOp {
    char tag[16]{};
    u32 w{0};
    u32 h{0};
    u32 full_w{0};
    u32 full_h{0};
    u32 color_fmt{0};
    char la[4]{'-', '-', '-', '\0'};
    char sa[4]{'-', '-', '-', '\0'};
    bool trimmed{false};
    bool memless{false};
    bool full_clear_dc{false};
    u32 draws{0};
    u32 verts{0};
    u32 lit_draws{0};
    u32 sh2_draws{0};
    u32 cube_draws{0};
    u32 fog_draws{0};
    u32 pt_draws{0};
    u32 pmask_draws{0};
    u32 p2a_draws{0};
    u32 atst_draws{0};
    u32 blend_draws{0};
    u32 fbf_draws{0};
    u32 dw_draws{0};
    u32 top_count{0};
    std::array<GpuProbeTopShader, 3> top{};
    u32 color_addr{0};
    u32 depth_addr{0};
    char note[192]{};
    double start_s{0.0};
    double end_s{0.0};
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

    // Temporary rc93 Metal 4 per-pass GPU probe hooks (zero cost when inactive).
    void BeginGpuProbeFrame(const char* label, u64 frame_num, double prev_g3_ms,
                            double prev_gfi_ms);
    void EndGpuProbeFrame();
    [[nodiscard]] bool IsGpuProbeActive() const noexcept { return gpu_probe_active; }
    [[nodiscard]] u32 GpuProbeOpCount() const noexcept;
    void AttachPendingProbeOp4(const GpuProbeOp& op);
    void RecordAndFlushProbeOp4(const GpuProbeOp& op);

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
    void MarkRenderWrite4(id<MTLTexture> tex0 = nil, id<MTLTexture> tex1 = nil) noexcept;
    void MarkRenderReadOnly4(id<MTLTexture> tex) noexcept;
    void NoteFragmentTextureRead4(id<MTLTexture> tex) noexcept;
    void MarkPresentReads4(id<MTLTexture> const* texs, u32 count,
                           bool includes_compute_read = true) noexcept;
    void MarkComputeOrBlitWrite4() noexcept;
    void MarkGpuWrite4() noexcept;
    void EmitRenderPassEntryBarrier4(id render_encoder);
    void EmitRenderPassEntryBarrier4(id render_encoder, id<MTLTexture> const* writes,
                                     u32 write_count, id<MTLTexture> const* reads,
                                     u32 read_count);
    void EnsureFragmentTextureReadable4(id render_encoder, id<MTLTexture> tex);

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
                           NSString* label,
                           id<MTLSharedEvent> wait_fi_event = nil,
                           u64 wait_fi_val = 0,
                           bool is_3ds_commit = false);

    /// Tracks textures read or written in the currently open uncommitted Metal 4 command buffer
    /// so unrelated `Surface::Upload()` calls can be submitted ahead of the open render pass
    /// without closing and splitting a high-res TBDR pass.
    void NoteTextureTouchedInCb4(id<MTLTexture> tex) noexcept;
    [[nodiscard]] bool IsTextureTouchedInCb4(id<MTLTexture> tex) const noexcept;
    bool SubmitPrePassUpload4(id<MTLTexture> dst, const std::function<void(id)>& encode_cb);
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

    struct ProbeFrameState {
        std::mutex mutex;
        const Instance* instance{nullptr};
        std::string label;
        u64 frame_num{0};
        double prev_g3_ms{0.0};
        double prev_gfi_ms{0.0};
        std::vector<GpuProbeOp> ops;
        u32 pending_ops{0};
        bool closed{false};
        bool emitted{false};
    };
    bool gpu_probe_active{false};
    std::shared_ptr<ProbeFrameState> probe_state;
    std::function<void(double, double)> pending_probe_cb4;
    char probe_compute_tag4[16]{};

    static constexpr u32 kCmdSlotCount4 = 16;
    static constexpr u32 kPresentSlotCount4 = 8;
    static constexpr u32 kPrePassSlotCount4 = 32;
    static constexpr u32 kTouchedTexCap4 = 128;
    static constexpr u32 kHazardTexCap4 = 128;
    static constexpr u32 kInlineRingSize4 = 4u * 1024u * 1024u;
    static constexpr u32 kWriteStageFragment4 = 1u << 0;
    static constexpr u32 kWriteStageComputeBlit4 = 1u << 1;
    struct HazardTexEntry4 {
        const void* tex_ptr{nullptr};
        u32 stages{0};
    };
    int active_slot4_idx{-1};
    u32 slot4_cursor{0};
    u32 present_slot4_cursor{0};
    u64 present_seq4{0};
    u32 prepass_slot4_cursor{0};
    u64 prepass_seq4{0};
    std::array<const void*, kTouchedTexCap4> cb_touched_tex_ptrs{};
    u32 cb_touched_tex_count{0};
    bool cb_touched_tex_overflow{false};
    std::array<HazardTexEntry4, kHazardTexCap4> frag_dirty_writes4{};
    u32 frag_dirty_writes_count4{0};
    u32 frag_dirty_overflow_stages4{0};
    std::array<HazardTexEntry4, kHazardTexCap4> frag_pending_reads4{};
    u32 frag_pending_reads_count4{0};
    u32 frag_reads_overflow_stages4{0};
    u32 pending_for_compute_blit4{0};
    u32 inline_cursor4{0};
    std::array<u64, 4> inline_quarter_ticks4{0, 0, 0, 0};
    u8* inline_mapped4{nullptr};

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
    void ClearHazardTables4() noexcept {
        frag_dirty_writes_count4 = 0;
        frag_dirty_overflow_stages4 = 0;
        frag_pending_reads_count4 = 0;
        frag_reads_overflow_stages4 = 0;
        pending_for_compute_blit4 = 0;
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
